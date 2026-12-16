;;; bagatelle--desktop-read-eca-test.el --- Tests for bagatelle--desktop-read-eca  -*- lexical-binding: t -*-

;; Copyright (C) 2026 Guillaume Marceau
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Run from the repo root:
;;   emacs -Q --batch -L . -l bagatelle--desktop-read-eca-test.el -f ert-run-tests-batch-and-exit
;; ECA itself is stubbed: sessions are plists, and `chat/open' requests are
;; queued so each test decides when and how they answer.

;;; Code:

(require 'ert)
(require 'cl-lib)
(add-to-list 'load-path
             (file-name-directory (or load-file-name buffer-file-name)))
(require 'bagatelle--desktop-read-eca)

(defvar eca--sessions nil)
(defvar eca-chat-history-page-size nil)
(defvar gm/bagatelle-eca-restore-test-requests nil
  "Pending stubbed `chat/open' requests, oldest first: (ID SUCCESS ERROR).")

(defun gm/bagatelle-eca-restore-test-session (root chats &optional status)
  "A fake session for ROOT with CHATS, an alist of (ID . BUFFER)."
  (list :root root :chats chats :status (or status 'started) :models ["some/model"]))

(defmacro gm/bagatelle-eca-restore-test-with-stubs (sessions &rest body)
  "Run BODY with ECA stubbed over SESSIONS, and snapshot files in a temp dir."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "eca-restore-test" t))
          (gm/bagatelle-eca-restore-file (expand-file-name "snap.eld" dir))
          (gm/bagatelle-eca-restore-previous-file (expand-file-name "snap.prev.eld" dir))
          (gm/bagatelle-eca-restore--last-snapshot nil)
          (gm/bagatelle-eca-restore-test-requests nil)
          (eca--sessions ,sessions))
     (unwind-protect
         (cl-letf (((symbol-function 'eca-vals) #'identity)
                   ((symbol-function 'eca-get)
                    (lambda (alist key) (cdr (assoc key alist))))
                   ((symbol-function 'eca--session-chats)
                    (lambda (s) (plist-get s :chats)))
                   ((symbol-function 'eca--session-workspace-folders)
                    (lambda (s) (list (plist-get s :root))))
                   ((symbol-function 'eca--session-status)
                    (lambda (s) (plist-get s :status)))
                   ((symbol-function 'eca--session-models)
                    (lambda (s) (plist-get s :models)))
                   ((symbol-function 'eca--session-last-chat-buffer) #'ignore)
                   ((symbol-function 'eca-chat-title)
                    (lambda () (buffer-name)))
                   ((symbol-function 'eca-chat--begin-opening) #'ignore)
                   ((symbol-function 'eca-chat--finish-opening) #'ignore)
                   ((symbol-function 'eca-chat--handle-open-response)
                    (lambda (_s _from id _res) id))
                   ((symbol-function 'eca-api-request-async)
                    (lambda (_s &rest args)
                      (setq gm/bagatelle-eca-restore-test-requests
                            (append gm/bagatelle-eca-restore-test-requests
                                    (list (list (plist-get (plist-get args :params) :chatId)
                                                (plist-get args :success-callback)
                                                (plist-get args :error-callback))))))))
           ,@body)
       (delete-directory dir t))))

(defun gm/bagatelle-eca-restore-test-answer (&optional fail)
  "Answer the oldest pending request, as a failure when FAIL."
  (pcase-let ((`(,_id ,ok ,err) (pop gm/bagatelle-eca-restore-test-requests)))
    (if fail (funcall err "boom") (funcall ok '(:found t)))))

;;;; Snapshot

(ert-deftest gm/bagatelle-eca-restore-test-open-chats-lists-live-chats-per-workspace ()
  (let ((a (generate-new-buffer "chat A"))
        (dead (generate-new-buffer "dead")))
    (kill-buffer dead)
    (unwind-protect
        (gm/bagatelle-eca-restore-test-with-stubs
            (list (gm/bagatelle-eca-restore-test-session "/w/one" `(("a" . ,a) ("d" . ,dead)))
                  (gm/bagatelle-eca-restore-test-session "/w/two" `(("x" . ,dead))))
          (should (equal (gm/bagatelle-eca-restore--open-chats) '(("/w/one" ("a" . "chat A"))))))
      (kill-buffer a))))

(ert-deftest gm/bagatelle-eca-restore-test-snapshot-skips-empty-and-unchanged ()
  (let ((a (generate-new-buffer "chat A")))
    (unwind-protect
        (gm/bagatelle-eca-restore-test-with-stubs
            (list (gm/bagatelle-eca-restore-test-session "/w/one" nil))
          ;; No open chat: nothing written, so an earlier list survives.
          (gm/bagatelle-eca-restore-snapshot)
          (should-not (file-exists-p gm/bagatelle-eca-restore-file))
          (setq eca--sessions (list (gm/bagatelle-eca-restore-test-session "/w/one" `(("a" . ,a)))))
          (gm/bagatelle-eca-restore-snapshot)
          (should (equal (plist-get (gm/bagatelle-eca-restore--read-snapshot gm/bagatelle-eca-restore-file) :chats)
                         '(("/w/one" ("a" . "chat A")))))
          (delete-file gm/bagatelle-eca-restore-file)
          (gm/bagatelle-eca-restore-snapshot)
          (should-not (file-exists-p gm/bagatelle-eca-restore-file)))
      (kill-buffer a))))

(ert-deftest gm/bagatelle-eca-restore-test-first-write-keeps-the-earlier-emacs-snapshot ()
  (gm/bagatelle-eca-restore-test-with-stubs nil
    (with-temp-file gm/bagatelle-eca-restore-file
      (prin1 '(:pid -1 :time "then" :chats (("/w/old" ("o" . "old")))) (current-buffer)))
    ;; Before this Emacs writes, the earlier snapshot is the current file.
    (should (equal (plist-get (gm/bagatelle-eca-restore--snapshot-to-restore) :time) "then"))
    (gm/bagatelle-eca-restore--write-snapshot '(("/w/new" ("n" . "new"))))
    ;; After, it has moved aside and is still what restore uses.
    (should (equal (plist-get (gm/bagatelle-eca-restore--snapshot-to-restore) :chats)
                   '(("/w/old" ("o" . "old")))))
    ;; A second write by this Emacs does not overwrite it.
    (gm/bagatelle-eca-restore--write-snapshot '(("/w/new2" ("n" . "new"))))
    (should (equal (plist-get (gm/bagatelle-eca-restore--snapshot-to-restore) :time) "then"))))

;;;; Restore

(ert-deftest gm/bagatelle-eca-restore-test-open-chat-ids-opens-one-at-a-time ()
  (let ((live (generate-new-buffer "live")) result)
    (unwind-protect
        (gm/bagatelle-eca-restore-test-with-stubs nil
          (let ((s (gm/bagatelle-eca-restore-test-session "/w" `(("b" . ,live)))))
            (gm/bagatelle-eca-restore--open-chat-ids s '("a" "b" "c" "d")
                                   (lambda (n already) (setq result (list n already))))
            (should (equal (mapcar #'car gm/bagatelle-eca-restore-test-requests) '("a")))
            (gm/bagatelle-eca-restore-test-answer)
            ;; "b" already has a buffer, so "c" is next.
            (should (equal (mapcar #'car gm/bagatelle-eca-restore-test-requests) '("c")))
            (gm/bagatelle-eca-restore-test-answer t)
            (should (equal (mapcar #'car gm/bagatelle-eca-restore-test-requests) '("d")))
            (should-not result)
            (gm/bagatelle-eca-restore-test-answer)
            (should (equal result (list 2 1)))))
      (kill-buffer live))))

(ert-deftest gm/bagatelle-eca-restore-test-open-chat-ids-continues-after-a-synchronous-error ()
  (let (result)
    (gm/bagatelle-eca-restore-test-with-stubs nil
      (cl-letf (((symbol-function 'eca-chat--begin-opening)
                 (lambda (_s id) (when (equal id "a") (user-error "Another chat is already opening")))))
        (gm/bagatelle-eca-restore--open-chat-ids (gm/bagatelle-eca-restore-test-session "/w" nil) '("a" "b")
                               (lambda (n already) (setq result (list n already))))
        (should (equal (mapcar #'car gm/bagatelle-eca-restore-test-requests) '("b")))
        (gm/bagatelle-eca-restore-test-answer)
        (should (equal result (list 1 0)))))))

(ert-deftest gm/bagatelle-eca-restore-test-restore-starts-sessions-and-skips-missing-workspaces ()
  (let ((root (make-temp-file "eca-ws" t)) started created)
    (unwind-protect
        (gm/bagatelle-eca-restore-test-with-stubs nil
          (with-temp-file gm/bagatelle-eca-restore-file
            (prin1 `(:pid -1 :time "then"
                          :chats ((,root ("a" . "A") ("b" . "B"))
                                  ("/no/such/dir" ("z" . "Z"))))
                   (current-buffer)))
          (cl-letf (((symbol-function 'require) #'ignore)
                    ((symbol-function 'eca-session-for-root) #'ignore)
                    ((symbol-function 'eca-create-session)
                     (lambda (roots) (push roots created)
                       (gm/bagatelle-eca-restore-test-session (car roots) nil 'stopped)))
                    ((symbol-function 'eca-start-session)
                     (lambda (s on-ready) (push (plist-get s :root) started)
                       (funcall on-ready s))))
            (gm/bagatelle-eca-restore-open-chats)
            (should (equal started (list root)))
            (should (equal created (list (list root))))
            (should (equal (mapcar #'car gm/bagatelle-eca-restore-test-requests) '("a")))))
      (delete-directory root t))))

(ert-deftest gm/bagatelle-eca-restore-test-waits-for-the-model-list ()
  (let ((session (list :models []))
        (gm/bagatelle-eca-restore-models-timeout 30)
        timers called)
    (gm/bagatelle-eca-restore-test-with-stubs nil
      (cl-letf (((symbol-function 'run-with-timer)
                 (lambda (_secs _repeat fn &rest _) (push fn timers))))
        (gm/bagatelle-eca-restore--when-models-ready session (lambda (_s) (setq called t)))
        ;; The server has not listed its models yet: keep waiting.
        (should-not called)
        (should (= (length timers) 1))
        (funcall (pop timers))
        (should-not called)
        ;; Models arrive: the next check goes ahead.
        (setf (plist-get session :models) ["a/b"])
        (funcall (pop timers))
        (should called)))))

(ert-deftest gm/bagatelle-eca-restore-test-gives-up-waiting-for-models ()
  (let ((gm/bagatelle-eca-restore-models-timeout 0) called)
    (gm/bagatelle-eca-restore-test-with-stubs nil
      (gm/bagatelle-eca-restore--when-models-ready
       (list :models []) (lambda (_s) (setq called t)))
      (should called))))

;;;; Desktop

(ert-deftest gm/bagatelle-eca-restore-test-save-desktop-never-asks ()
  (require 'desktop)          ; so the function's own require keeps the stub
  (let (saved asked)
    (cl-letf (((symbol-function 'desktop-save)
               (lambda (dir release)
                 (setq asked (yes-or-no-p "Overwrite this desktop file? "))
                 (push (list dir release) saved))))
      (let ((noninteractive nil)
            (gm/bagatelle-eca-restore-desktop-autosave t)
            (gm/bagatelle-eca-restore-desktop-dir "/tmp/desk/"))
        (gm/bagatelle-eca-restore-save-desktop)
        (should (equal saved '(("/tmp/desk/" t))))
        (should (eq asked t))
        ;; Turned off: no save.
        (let ((gm/bagatelle-eca-restore-desktop-autosave nil))
          (gm/bagatelle-eca-restore-save-desktop))
        (should (= (length saved) 1)))
      ;; Batch Emacs never saves.
      (gm/bagatelle-eca-restore-save-desktop)
      (should (= (length saved) 1)))))

(ert-deftest gm/bagatelle-eca-restore-test-loading-sets-up-hooks ()
  (should (memq #'gm/bagatelle-eca-restore-save-desktop kill-emacs-hook))
  (should (memq #'gm/bagatelle-eca-restore-open-chats desktop-after-read-hook)))

;;; bagatelle--desktop-read-eca-test.el ends here
