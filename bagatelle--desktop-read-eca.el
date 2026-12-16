;;; bagatelle--desktop-read-eca.el --- Reopen the Emacs layout and ECA chats after Emacs dies  -*- lexical-binding: t -*-

;; Copyright (C) 2026 Guillaume Marceau

;; Author: Guillaume Marceau
;; URL: https://github.com/gmarceau/emacs-bagatelle--desktop-read-eca
;; Version: 0.1.0
;; Package-Requires: ((emacs "28.1") (eca "0"))
;; Keywords: convenience, tools

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A force quit or crash skips `kill-emacs-hook', so this package saves
;; while Emacs runs:
;;
;; - the buffers and window layout, with desktop.el, every
;;   `gm/bagatelle-eca-restore-desktop-interval' seconds and at quit;
;; - the list of open ECA chats, per workspace, every
;;   `gm/bagatelle-eca-restore-interval' seconds and whenever ECA
;;   sessions change.
;;
;; `desktop-save-mode' stays off, so nothing comes back at startup.
;; After a restart, M-x desktop-read restores the layout and then
;; starts each workspace's ECA session and reopens its chats.  M-x
;; gm/bagatelle-eca-restore-open-chats reopens only the chats.  It
;; never runs at startup: a chat that was mid-tool-call when Emacs died
;; could jam it again before it is usable.
;;
;; Loading this file sets everything up; there is no mode to turn on.

;;; Code:

(require 'cl-lib)

(declare-function eca-vals "eca-util")
(declare-function eca-get "eca-util")
(declare-function eca-session-for-root "eca-util")
(declare-function eca-create-session "eca-util")
(declare-function eca-start-session "eca")
(declare-function eca--session-status "eca-util")
(declare-function eca--session-chats "eca-util")
(declare-function eca--session-models "eca-util")
(declare-function eca--session-workspace-folders "eca-util")
(declare-function eca-api-request-async "eca-api")
(declare-function eca-chat-title "eca-chat")
(declare-function eca-chat--begin-opening "eca-chat")
(declare-function eca-chat--finish-opening "eca-chat")
(declare-function eca-chat--handle-open-response "eca-chat")
(declare-function eca--session-last-chat-buffer "eca-util")
(declare-function desktop-save "desktop")
(defvar eca--sessions)
(defvar eca-chat-history-page-size)

(defgroup gm/bagatelle-eca-restore nil
  "Save the layout and open ECA chats while Emacs runs; reopen them after a crash."
  :group 'tools
  :prefix "gm/bagatelle-eca-restore-")

(defcustom gm/bagatelle-eca-restore-file
  (locate-user-emacs-file "eca-open-chats.eld")
  "Where the open ECA chats are written.
The previous Emacs's copy is kept beside it as
`gm/bagatelle-eca-restore-previous-file'."
  :type 'file)

(defcustom gm/bagatelle-eca-restore-previous-file
  (locate-user-emacs-file "eca-open-chats.prev.eld")
  "The snapshot left by an earlier Emacs, moved aside on this Emacs's first write."
  :type 'file)

(defcustom gm/bagatelle-eca-restore-interval 60
  "Seconds between snapshots of the open ECA chats.
Read when ECA loads."
  :type 'natnum)

(defcustom gm/bagatelle-eca-restore-desktop-autosave t
  "Non-nil means save the desktop on a timer and at quit.
Set it to nil to keep your own desktop.el set-up; the chats still
come back after `desktop-read'."
  :type 'boolean)

(defcustom gm/bagatelle-eca-restore-desktop-interval 1800
  "Seconds between saves of the desktop, or nil for none (still saved at quit).
Read when this file loads."
  :type '(choice (const :tag "Only at quit" nil) natnum))

(defcustom gm/bagatelle-eca-restore-desktop-dir user-emacs-directory
  "The directory the desktop is saved to.
\\[desktop-read] finds the file by itself only in a directory listed
in `desktop-path'.  The default directory is listed there."
  :type 'directory)

(defvar gm/bagatelle-eca-restore--timer nil
  "The timer that snapshots the open ECA chats, once ECA has loaded.")
(defvar gm/bagatelle-eca-restore--desktop-timer nil
  "The timer that saves the desktop, or nil when there is none.")
(defvar gm/bagatelle-eca-restore--last-snapshot nil
  "The chats last written, so an unchanged list is not rewritten.")

;;;; Snapshot

(defun gm/bagatelle-eca-restore--open-chats ()
  "Return the chats that have a live buffer, grouped by workspace.
The value is ((ROOT (ID . TITLE)...)...).  A workspace with no open
chat is left out, so there is nothing to restart for it."
  (cl-loop
   for session in (eca-vals eca--sessions)
   for chats = (cl-loop for (id . buf) in (eca--session-chats session)
                        when (and (stringp id) (buffer-live-p buf))
                        collect (cons id (with-current-buffer buf
                                           (or (ignore-errors
                                                 (substring-no-properties
                                                  (eca-chat-title)))
                                               ""))))
   when chats
   collect (cons (car (eca--session-workspace-folders session)) chats)))

(defun gm/bagatelle-eca-restore--read-snapshot (file)
  "Return the plist in FILE, or nil when FILE is missing or unreadable."
  (when (file-readable-p file)
    (ignore-errors
      (with-temp-buffer
        (insert-file-contents file)
        (read (current-buffer))))))

(defun gm/bagatelle-eca-restore--write-snapshot (chats)
  "Write CHATS to `gm/bagatelle-eca-restore-file'.
The first write of this Emacs moves an earlier Emacs's file aside to
`gm/bagatelle-eca-restore-previous-file', so opening one chat before
restoring does not lose the full list.  The file is replaced in one
step, so a crash in the middle of a write leaves the old one whole."
  (let ((old (gm/bagatelle-eca-restore--read-snapshot gm/bagatelle-eca-restore-file)))
    (when (and old (not (equal (plist-get old :pid) (emacs-pid))))
      (rename-file gm/bagatelle-eca-restore-file gm/bagatelle-eca-restore-previous-file t)))
  (let ((tmp (concat gm/bagatelle-eca-restore-file ".tmp")))
    (with-temp-file tmp
      (let ((print-length nil) (print-level nil))
        (prin1 (list :pid (emacs-pid)
                     :time (format-time-string "%F %T")
                     :chats chats)
               (current-buffer))))
    (rename-file tmp gm/bagatelle-eca-restore-file t)))

(defun gm/bagatelle-eca-restore-snapshot ()
  "Record the open ECA chats in `gm/bagatelle-eca-restore-file'.
This is the list \\[gm/bagatelle-eca-restore-open-chats] reopens after
Emacs dies.  Writes nothing when no chat is open, so a fresh Emacs
keeps the last list, and nothing when the list has not changed."
  (interactive)
  (with-demoted-errors "gm/bagatelle-eca-restore-snapshot: %S"
    (when (bound-and-true-p eca--sessions)
      (let ((chats (gm/bagatelle-eca-restore--open-chats)))
        (when (and chats (not (equal chats gm/bagatelle-eca-restore--last-snapshot)))
          (gm/bagatelle-eca-restore--write-snapshot chats)
          (setq gm/bagatelle-eca-restore--last-snapshot chats))))))

(defun gm/bagatelle-eca-restore--snapshot-enable ()
  "Start recording the open ECA chats on a timer and on session changes.
Runs once ECA has loaded: before that there is no chat to record."
  (add-hook 'eca-sessions-updated-hook #'gm/bagatelle-eca-restore-snapshot)
  (unless (timerp gm/bagatelle-eca-restore--timer)
    (setq gm/bagatelle-eca-restore--timer
          (run-with-timer gm/bagatelle-eca-restore-interval gm/bagatelle-eca-restore-interval
                          #'gm/bagatelle-eca-restore-snapshot))))

;;;; Restore

(defun gm/bagatelle-eca-restore--snapshot-to-restore ()
  "Return the snapshot an earlier Emacs wrote, or nil.
That is the current file unless this Emacs has already written it, in
which case the earlier one was moved to the previous file."
  (let ((cur (gm/bagatelle-eca-restore--read-snapshot gm/bagatelle-eca-restore-file)))
    (if (and cur (not (equal (plist-get cur :pid) (emacs-pid))))
        cur
      (gm/bagatelle-eca-restore--read-snapshot gm/bagatelle-eca-restore-previous-file))))

(defcustom gm/bagatelle-eca-restore-models-timeout 30
  "Seconds to wait for a restarted ECA server to list its models.
Chats are reopened after that even when the list is still empty."
  :type 'natnum)

(defun gm/bagatelle-eca-restore--when-models-ready (session fn)
  "Call FN with SESSION once SESSION's server has listed its models.
A server that has just started answers `chat/open' before it knows its
models, so a chat comes back without its model.  The list arrives in
a `config/updated' that also resets every open chat to the default
model, so waiting for the list also avoids that reset.  Gives up after
`gm/bagatelle-eca-restore-models-timeout' seconds and calls FN anyway."
  (let ((deadline (+ (float-time) gm/bagatelle-eca-restore-models-timeout)))
    (cl-labels
        ((check ()
           (if (or (> (length (eca--session-models session)) 0)
                   (>= (float-time) deadline))
               (funcall fn session)
             (run-with-timer 0.2 nil #'check))))
      (check))))

(defun gm/bagatelle-eca-restore--open-chat-ids (session ids done)
  "Reopen the chats IDS in SESSION, one after another, in the background.
Then call DONE with the number reopened and the number already open.
ECA opens one chat at a time per session, so each chat is asked for
only when the one before has answered.  A chat that fails is reported
in a message and the rest still open."
  (let ((opened 0) (already 0))
    (cl-labels
        ((next (rest)
           (let ((id (car rest)))
             (cond
              ((null rest) (funcall done opened already))
              ((buffer-live-p (eca-get (eca--session-chats session) id))
               (cl-incf already)
               (next (cdr rest)))
              (t
               (condition-case err
                   (open id (cdr rest))
                 (error
                  (eca-chat--finish-opening session id)
                  (message "ECA restore: could not reopen %s: %S" id err)
                  (next (cdr rest))))))))
         (open (id rest)
               (let ((from-buf (eca--session-last-chat-buffer session)))
                 (eca-chat--begin-opening session id)
                 (eca-api-request-async
                  session
                  :method "chat/open"
                  :params (append (list :chatId id)
                                  (when (bound-and-true-p eca-chat-history-page-size)
                                    (list :limit eca-chat-history-page-size)))
                  :success-callback
                  (lambda (res)
                    (with-demoted-errors "gm/bagatelle-eca-restore-open-chats: %S"
                      (when (eca-chat--handle-open-response
                             session from-buf id res)
                        (cl-incf opened)))
                    (next rest))
                  :error-callback
                  (lambda (err)
                    (eca-chat--finish-opening session id)
                    (message "ECA restore: could not reopen %s: %S" id err)
                    (next rest))))))
      (next ids))))

(defun gm/bagatelle-eca-restore-open-chats ()
  "Reopen the ECA chats that were open when the last Emacs stopped.
Starts the ECA session of each workspace in the last snapshot, then
reopens its chats.  Returns right away; a message reports each
workspace as its chats come back.

\\[desktop-read] runs this after it restores the layout.  It never runs
at startup: a chat that was in the middle of a tool call when Emacs
died could jam the new Emacs before you can use it."
  (interactive)
  (require 'eca)
  (require 'eca-chat)
  (let* ((snap (gm/bagatelle-eca-restore--snapshot-to-restore))
         (entries (plist-get snap :chats)))
    (if (null entries)
        (message "ECA restore: no snapshot of open chats to restore")
      (message "ECA restore: %d workspace(s) from the snapshot of %s"
               (length entries) (plist-get snap :time))
      (dolist (entry entries)
        (let* ((root (car entry))
               (ids (mapcar #'car (cdr entry))))
          (if (not (file-directory-p root))
              (message "ECA restore: skipping %s, which no longer exists" root)
            (let* ((default-directory (file-name-as-directory root))
                   (session (or (eca-session-for-root root)
                                (eca-create-session (list root)))))
              (if (eq (eca--session-status session) 'starting)
                  (message "ECA restore: %s is still starting; run again when it is up" root)
                (eca-start-session
                 session
                 (lambda (s)
                   (gm/bagatelle-eca-restore--when-models-ready
                    s
                    (lambda (s)
                      (gm/bagatelle-eca-restore--open-chat-ids
                       s ids
                       (lambda (n already)
                         (message "ECA restore: %s: reopened %d, %d already open, %d failed"
                                  (file-name-nondirectory root) n already
                                  (- (length ids) n already))))))))))))))))

;;;; Desktop

(defun gm/bagatelle-eca-restore-save-desktop ()
  "Save the buffers and window layout now, without asking.
They go to `gm/bagatelle-eca-restore-desktop-dir', for \\[desktop-read]
to bring back.  A timer and `kill-emacs-hook' call this, and a question
from a timer would block Emacs, so the save always overwrites: restore
within one interval of restarting, or the new session's layout replaces
the old one.

Does nothing in batch Emacs or when
`gm/bagatelle-eca-restore-desktop-autosave' is nil."
  (interactive)
  (when (and gm/bagatelle-eca-restore-desktop-autosave (not noninteractive))
    (with-demoted-errors "gm/bagatelle-eca-restore-save-desktop: %S"
      (require 'desktop)
      ;; Until desktop-read runs, `desktop-save' asks "Overwrite this
      ;; desktop file?"; from a timer that blocks Emacs, so answer yes.
      ;; RELEASE (t) leaves no lock for `desktop-read' to ask about.
      (cl-letf (((symbol-function 'yes-or-no-p) #'always))
        (desktop-save gm/bagatelle-eca-restore-desktop-dir t)))))

;;;; Set-up, when this file loads

;; The first two forms save the desktop: at quit, and on a timer for the
;; quits that skip `kill-emacs-hook'.
(add-hook 'kill-emacs-hook #'gm/bagatelle-eca-restore-save-desktop)
(when (and gm/bagatelle-eca-restore-desktop-interval
           (not noninteractive)
           (not (timerp gm/bagatelle-eca-restore--desktop-timer)))
  (setq gm/bagatelle-eca-restore--desktop-timer
        (run-with-timer gm/bagatelle-eca-restore-desktop-interval
                        gm/bagatelle-eca-restore-desktop-interval
                        #'gm/bagatelle-eca-restore-save-desktop)))
;; The chat list is recorded once ECA has loaded.
(with-eval-after-load 'eca (gm/bagatelle-eca-restore--snapshot-enable))
;; M-x desktop-read reopens the chats after the layout.
(add-hook 'desktop-after-read-hook #'gm/bagatelle-eca-restore-open-chats)

(provide 'bagatelle--desktop-read-eca)
;;; bagatelle--desktop-read-eca.el ends here
