;;; llm-test.el --- LLM-driven testing for packages -*- lexical-binding: t -*-

;; Copyright (c) 2026  Andrew Hyatt <ahyatt@gmail.com>

;; Author: Andrew Hyatt <ahyatt@gmail.com>
;; Homepage: https://github.com/ahyatt/llm-test
;; Package-Requires: ((emacs "29.1") (llm "0.18.0") (yaml "0.5.0") (futur "1.2"))
;; Keywords: testing, tools
;; Version: 0.2.2
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; This program is free software; you can redistribute it and/or
;; modify it under the terms of the GNU General Public License as
;; published by the Free Software Foundation; either version 3 of the
;; License, or (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful, but
;; WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
;; General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with GNU Emacs.  If not, see <http://www.gnu.org/licenses/>.

;;; Commentary:
;; llm-test is a testing library that uses LLM agents to interpret
;; natural-language test specifications (written in YAML) and execute them
;; against a fresh Emacs process.  Tests are registered as ERT tests, so they
;; integrate with the standard Emacs test infrastructure.
;;
;; Usage:
;;   (require 'llm-test)
;;   (setq llm-test-provider (make-llm-openai :key "..."))
;;   ;; or set LLM_TEST_DEBUG=file LLM_TEST_PROVIDER_ELISP in the environment
;;   (llm-test-register-tests "path/to/testscripts/")

;;; Code:

(require 'llm)
(require 'yaml)
(require 'llm-openai nil t)
(require 'llm-claude nil t)
(require 'llm-gemini nil t)
(require 'llm-vertex nil t)
(require 'llm-ollama nil t)

(require 'ert)
(require 'cl-lib)
(require 'seq)
(require 'futur)
(require 'json)

(defgroup llm-test nil
  "LLM-driven testing for Emacs packages."
  :group 'tools)

(defcustom llm-test-emacs-executable "emacs"
  "Path to the Emacs executable used to run tests.
A fresh Emacs process (`emacs -Q') is launched for each test."
  :type 'string
  :group 'llm-test)

(defcustom llm-test-provider nil
  "The LLM provider to use for the test agent.
This should be an object created by one of the `make-llm-*' constructors
from the `llm' package."
  :type 'sexp
  :group 'llm-test)

(defcustom llm-test-decision-provider nil
  "Provider used to choose actions with `llm-decide'.
When nil, use the existing chat agent.  A decision provider can also be
set with `LLM_TEST_DECISION_PROVIDER_ELISP'."
  :type 'sexp
  :group 'llm-test)

(defcustom llm-test-decision-min-confidence 0.35
  "Minimum confidence required to execute a decision action."
  :type 'number
  :group 'llm-test)

(defcustom llm-test-decision-max-actions 30
  "Maximum decision actions before handing the test to the chat agent."
  :type 'integer
  :group 'llm-test)

(defcustom llm-test-plan-decision-actions nil
  "When non-nil, plan ordered user operations and milestone assertions.
The chat provider plans before execution.  The decision provider then chooses
operations and judges their results as the frame changes."
  :type 'boolean
  :group 'llm-test)

(defcustom llm-test-free-decision-actions nil
  "When non-nil, let decisions pursue milestones with alternative actions.
Requires `llm-test-plan-decision-actions' and a decision provider.
Planned actions are suggestions.  Native UI bindings are added dynamically."
  :type 'boolean
  :group 'llm-test)

(defcustom llm-test-free-evidence-threshold 0.7
  "Minimum Boolean evidence for free assertion verdicts and UI acceptance.
Missing or ambiguous evidence permits further observation or recovery."
  :type 'number
  :group 'llm-test)

(defcustom llm-test-free-check-actions nil
  "When non-nil, independently check free action proposals before execution.
The decision provider checks the actual target and input phase.  Declined
proposals do not execute and are suppressed until the visible state changes."
  :type 'boolean
  :group 'llm-test)

(defcustom llm-test-free-review-after-actions 12
  "Review a free route after this many UI actions without goal/check progress.
Observation waits do not count.  Reviews remain subject to their total budget."
  :type 'natnum
  :group 'llm-test)

(defcustom llm-test-free-history-snapshot-budget 8000
  "Character budget for past visual snapshots in free decision context.
The current frame and all action, input-transition and judgment records remain.
Full snapshots are retained in debug logs."
  :type 'natnum
  :group 'llm-test)

(defcustom llm-test-decision-max-extensions 2
  "Maximum requests to chat for missing decision actions during a test."
  :type 'natnum
  :group 'llm-test)

(defcustom llm-test-free-action-min-confidence 0.0
  "Minimum confidence for an applicable free-mode action or control signal.
Several routes can be useful, so low separation does not imply missing actions.
Assertion and prerequisite judgments still use
`llm-test-decision-min-confidence'."
  :type 'float
  :group 'llm-test)

(defcustom llm-test-decision-max-reviews 1
  "Maximum planning-only progress reviews in a free decision test.
Reviews can acknowledge an observed prerequisite or propose recovery actions.
They cannot execute tools, bypass native facts, or change test assertions."
  :type 'natnum
  :group 'llm-test)

(defcustom llm-test-planner-provider nil
  "Chat provider for the initial decision action plan.
When nil, use the regular test chat provider.  Command-line tests may set
`LLM_TEST_PLANNER_PROVIDER_ELISP' to a provider constructor expression."
  :type 'sexp
  :group 'llm-test)

(defun llm-test--planner-provider (&optional provider)
  "Return the planning provider, falling back to PROVIDER."
  (or llm-test-planner-provider
      (when-let* ((form (getenv "LLM_TEST_PLANNER_PROVIDER_ELISP")))
        (unless (string-empty-p (string-trim form))
          (llm-test--provider-from-elisp form)))
      (llm-test--resolve-provider provider)))

(defun llm-test--decision-provider ()
  "Return the configured decision provider, if any."
  (or llm-test-decision-provider
      (when-let* ((form (getenv "LLM_TEST_DECISION_PROVIDER_ELISP")))
        (unless (string-empty-p (string-trim form))
          (llm-test--provider-from-elisp form)))))

(defcustom llm-test-provider-elisp-environment-variable
  "LLM_TEST_PROVIDER_ELISP"
  "Environment variable containing Elisp to construct a provider.
When `llm-test-provider' and `:provider' are both nil, `llm-test'
evaluates the value of this environment variable and uses the result as
the provider.  The Elisp is trusted and should construct an LLM provider
object, typically with a single `progn' form."
  :type 'string
  :group 'llm-test)

(defun llm-test--provider-from-elisp (provider-elisp)
  "Evaluate PROVIDER-ELISP and return the resulting provider."
  (let* ((trimmed (string-trim provider-elisp))
         (read-result (read-from-string trimmed))
         (form (car read-result))
         (position (cdr read-result)))
    (unless (string-match-p "\\`[[:space:]]*\\'"
                            (substring trimmed position))
      (error "Provider Elisp contained trailing data"))
    (let ((provider (eval form t)))
      (unless provider
        (error "Provider Elisp evaluated to nil"))
      provider)))

(defun llm-test--provider-from-environment ()
  "Return a provider constructed from the environment, or nil if unset."
  (let ((provider-elisp
         (getenv llm-test-provider-elisp-environment-variable)))
    (when (and provider-elisp
               (not (string-match-p "\\`[[:space:]]*\\'" provider-elisp)))
      (condition-case err
          (llm-test--provider-from-elisp provider-elisp)
        (error
         (error "Failed to evaluate %s: %s"
                llm-test-provider-elisp-environment-variable
                (error-message-string err)))))))

(defun llm-test--resolve-provider (&optional provider)
  "Resolve PROVIDER, falling back to configuration and the environment.
Explicit PROVIDER takes precedence."
  (or provider
      llm-test-provider
      (llm-test--provider-from-environment)
      (error
       "No LLM provider configured.  Set `llm-test-provider', pass :provider, or set %s"
       llm-test-provider-elisp-environment-variable)))

(defcustom llm-test-frame-width 80
  "Width in columns of the frame created in the test Emacs process."
  :type 'integer
  :group 'llm-test)

(defcustom llm-test-frame-height 40
  "Height in lines of the frame created in the test Emacs process."
  :type 'integer
  :group 'llm-test)

(defcustom llm-test-warnings-as-errors nil
  "When non-nil, any improvement suggestions cause the test to fail."
  :type 'boolean
  :group 'llm-test)

;;; Data Structures

(cl-defstruct llm-test-spec
  "A single test specification."
  description expected-failure)

(cl-defstruct llm-test-group
  "A group of tests with shared setup."
  name setup tests)

;;; YAML Parsing

(defun llm-test--parse-yaml-string (yaml-string)
  "Parse YAML-STRING into a list of `llm-test-group' structs.
The YAML should contain a single group document with keys:
  group: <name>
  setup: <natural language setup description>
  tests:
    - description: <test description>
      expected-failure: <boolean>"
  (let* ((parsed (yaml-parse-string yaml-string))
         (group-name (gethash 'group parsed))
         (setup (gethash 'setup parsed))
         (tests-array (gethash 'tests parsed))
         (tests (mapcar (lambda (test-hash)
                          (make-llm-test-spec
                           :description (gethash 'description test-hash)
                           :expected-failure (gethash 'expected-failure test-hash)))
                        (append tests-array nil))))
    (unless group-name
      (error "YAML test spec missing required 'group' key"))
    (unless tests
      (error "YAML test spec missing required 'tests' key"))
    (make-llm-test-group
     :name group-name
     :setup (or setup "")
     :tests tests)))

(defun llm-test--parse-yaml-file (file)
  "Parse a YAML test FILE into a `llm-test-group' struct."
  (llm-test--parse-yaml-string
   (with-temp-buffer
     (insert-file-contents file)
     (buffer-string))))

;;; Emacs Subprocess Control

(defcustom llm-test-timeout 30
  "Timeout in seconds for evaluating expressions in the test Emacs process."
  :type 'integer
  :group 'llm-test)

(defvar llm-test--server-name-counter 0
  "Counter for generating unique server names.")

(defconst llm-test--frame-state-helper-elisp
  "(require 'cl-lib)
(require 'json)
(defvar llm-test--observed-keys nil)
(defvar llm-test--observed-modes nil)
(defvar llm-test--record-command-events nil)
(defvar llm-test--command-sequence 0)
(defvar llm-test--command-events nil)
(defun llm-test--observe-native-command (command &rest _)
  (when (and llm-test--record-command-events (symbolp command))
    (push (list :sequence (cl-incf llm-test--command-sequence)
                :command (symbol-name command)) llm-test--command-events)
    (setq llm-test--command-events (seq-take llm-test--command-events 20))))
(advice-add 'call-interactively :before #'llm-test--observe-native-command)
(defvar llm-test--input-request nil)
(defvar llm-test--pending-display nil)
(defvar llm-test--last-message nil)

(defun llm-test--observe-message (&rest args)
  (setq llm-test--last-message
        (when (car args) (apply #'format-message args))))
(advice-add 'message :after #'llm-test--observe-message)

(defun llm-test--observe-read-event (fn &rest args)
  (if (and (nth 2 args) (not (car args)))
      (let ((llm-test--pending-display (nth 2 args)))
        (apply fn args))
    (let ((llm-test--input-request
           (list :kind \"key\" :prompt (or (car args) (current-message)
                                              llm-test--last-message))))
      (apply fn args))))
(advice-add 'read-event :around #'llm-test--observe-read-event)

(defun llm-test--paste-minibuffer-text (text)
  (unless (active-minibuffer-window)
    (error \"No active minibuffer\"))
  (unless (eq (key-binding (vector 25)) 'yank)
    (error \"The current minibuffer does not provide the normal paste binding\"))
  (let* ((kill-ring (list text))
         (kill-ring-yank-pointer kill-ring)
         (interprogram-paste-function nil)
         (interprogram-cut-function nil))
    (execute-kbd-macro (vector 25)))
  (when (and (active-minibuffer-window)
             (bound-and-true-p icomplete-mode)
             (fboundp 'icomplete-exhibit))
    (with-current-buffer (window-buffer (active-minibuffer-window))
      (icomplete-exhibit))))

(defun llm-test--plain-string (value)
  (cond
   ((stringp value) (substring-no-properties value))
   ((and (consp value) (stringp (car value)))
    (substring-no-properties (car value)))
   (t nil)))

(defun llm-test--display-replacement (value)
  (cond
   ((null value) nil)
   ((llm-test--plain-string value))
   (t \"[display]\")))

(defun llm-test--add-event (table pos string)
  (when (and string pos)
    (puthash pos (append (gethash pos table) (list string)) table)))

(defun llm-test--append-events (table pos pieces)
  (dolist (string (gethash pos table))
    (push string pieces))
  pieces)

(defun llm-test--display-state-at (pos end)
  (let* ((display-data (get-char-property-and-overlay pos 'display))
         (overlay (cdr display-data))
         (display (llm-test--display-replacement
                   (car display-data)))
         (display-end
          (if overlay
              (overlay-end overlay)
            (next-single-char-property-change
             pos 'display nil end))))
    (when display
      (list display overlay display-end))))

(defun llm-test--next-boundary (pos end)
  (min end
       (next-overlay-change pos)
       (next-single-char-property-change pos 'display nil end)))

(defun llm-test--next-display-change (pos end active-state)
  (let ((next (llm-test--next-boundary pos end)))
    (while (and (< next end)
                (equal (llm-test--display-state-at next end)
                       active-state))
      (setq next (llm-test--next-boundary next end)))
    next))

(defun llm-test--window-contents-range (w start-pos end-pos)
  (with-current-buffer (window-buffer w)
    (let* ((overlays (cl-remove-duplicates
                      (append (overlays-in start-pos end-pos)
                              (overlays-at start-pos)
                              (overlays-at end-pos))
                      :test #'eq))
           (before-table (make-hash-table :test #'eql))
           (after-table (make-hash-table :test #'eql))
           (pieces nil)
           (pos start-pos))
      (dolist (ov overlays)
        (let* ((ov-start (overlay-start ov))
               (ov-end (overlay-end ov))
               (before
                (llm-test--plain-string
                 (overlay-get ov 'before-string)))
               (after
                (llm-test--plain-string
                 (overlay-get ov 'after-string)))
               (display
                (llm-test--display-replacement
                 (overlay-get ov 'display))))
          (when (and before ov-start
                     (<= start-pos ov-start) (<= ov-start end-pos))
            (llm-test--add-event before-table ov-start before))
          (when (and display ov-start ov-end (= ov-start ov-end)
                     (<= start-pos ov-start) (<= ov-start end-pos))
            (llm-test--add-event before-table ov-start display))
          (when (and after ov-end
                     (<= start-pos ov-end) (<= ov-end end-pos))
            (llm-test--add-event
             (if (and ov-start (= ov-start ov-end))
                 before-table
               after-table)
             ov-end
             after))))
      (while (< pos end-pos)
        (setq pieces
              (llm-test--append-events before-table pos pieces))
        (let ((display-state
               (llm-test--display-state-at pos end-pos)))
          (if display-state
              (let* ((display (car display-state))
                     (next-pos
                      (llm-test--next-display-change
                       pos end-pos display-state)))
                (push display pieces)
                (setq pos next-pos)
                (setq pieces
                      (llm-test--append-events
                       after-table pos pieces)))
            (let ((next-pos
                   (llm-test--next-boundary pos end-pos)))
              (push (buffer-substring-no-properties pos next-pos)
                    pieces)
              (setq pos next-pos)
              (setq pieces
                    (llm-test--append-events
                     after-table pos pieces))))))
      (setq pieces
            (llm-test--append-events before-table pos pieces))
      (apply #'concat (nreverse pieces)))))

(defun llm-test--window-lines (w)
  (with-current-buffer (window-buffer w)
    (save-excursion
      (save-restriction
        (widen)
        (let* ((start (window-start w))
               (end (window-end w t))
               (lines nil))
          (goto-char start)
          (while (< (point) end)
            (let ((line-start (point)))
              (vertical-motion 1 w)
              (let ((line-end (point)))
                (if (<= line-end line-start)
                    (goto-char end) ; avoid infinite loop
                  (push (concat
                         (let ((prefix (get-char-property
                                        line-start
                                        (if (= line-start
                                               (save-excursion
                                                 (goto-char line-start)
                                                 (line-beginning-position)))
                                            'line-prefix 'wrap-prefix) w)))
                           (if (stringp prefix)
                               (substring-no-properties prefix) \"\"))
                         (llm-test--window-contents-range w line-start line-end))
                        lines)))))
          (nreverse lines))))))

(defun llm-test--window-point-state (w)
  (with-current-buffer (window-buffer w)
    (save-excursion
      (goto-char (window-point w))
      (list :point (point) :point-line (line-number-at-pos)
            :point-column (current-column)
            :point-line-text
            (when (<= (window-start w) (point) (window-end w t))
              (llm-test--window-contents-range
               w (max (window-start w) (line-beginning-position))
               (min (window-end w t) (line-end-position))))))))

(defun llm-test--window-highlights (w)
  (with-current-buffer (window-buffer w)
    (vconcat
     (cl-loop for overlay in (overlays-in (window-start w) (window-end w t))
              for face = (overlay-get overlay 'face)
              when (and face (not (overlay-get overlay 'invisible)))
              collect
              (let ((start (max (window-start w) (overlay-start overlay)))
                    (end (min (window-end w t) (overlay-end overlay))))
                (list :start start :end end :face (format \"%s\" face)
                      :text (llm-test--window-contents-range w start end)))))))

(defun llm-test--window-display-transformed-p (w)
  (with-current-buffer (window-buffer w)
    (let ((start (window-start w)) (end (window-end w t)))
      (and (or (text-property-not-all start end 'display nil)
               (text-property-not-all start end 'line-prefix nil)
               (text-property-not-all start end 'wrap-prefix nil)
               (text-property-not-all start end 'invisible nil)
               (cl-some (lambda (overlay)
                          (or (overlay-get overlay 'display)
                              (overlay-get overlay 'invisible)))
                        (overlays-in start end))) t))))

(defun llm-test--capture-frame-state ()
  (redisplay t)
  (let* ((wins (window-list nil 'no-minibuf))
         (windows (make-vector 0 nil))
         (win-num 0)
         (selected-win-num nil))
    (dolist (w wins)
      (let* ((buf (window-buffer w))
             (name (buffer-name buf)))
        (unless (string= name \"*Warnings*\")
          (when (eq w (selected-window))
            (setq selected-win-num win-num))
          (setq windows
                (vconcat windows
                         (list
                          (let ((hdr (with-current-buffer buf
                                       (when header-line-format
                                         (format-mode-line header-line-format nil w buf)))))
                            (append
                             (list :number win-num
                                   :buffer name
                                   :mode (with-current-buffer buf (symbol-name major-mode))
                                   :read-only (with-current-buffer buf buffer-read-only)
                                   :minor-modes
                                   (with-current-buffer buf
                                     (apply #'vector
                                            (delq nil
                                                  (mapcar
                                                   (lambda (symbol)
                                                     (when (and (boundp symbol)
                                                                (symbol-value symbol))
                                                       (symbol-name symbol)))
                                                   (delete-dups
                                                    (append minor-mode-list
                                                            llm-test--observed-modes))))))
                                   :point-min (with-current-buffer buf (point-min))
                                   :point-max (with-current-buffer buf (point-max))
                                   :visible-start (window-start w)
                                   :visible-end (window-end w t)
                                   :display-transformed
                                   (or (llm-test--window-display-transformed-p w)
                                       json-false)
                                   :highlights (llm-test--window-highlights w)
                                   :lines (apply #'vector (llm-test--window-lines w)))
                             (llm-test--window-point-state w)
                             (when hdr (list :header-line hdr)))))))
          (setq win-num (1+ win-num)))))
    (let ((mini-win (active-minibuffer-window))
          (msg (current-message)))
      (json-encode
       (list :selected-window
             (list :number selected-win-num
                   :buffer (buffer-name (window-buffer (selected-window))))
             :windows windows
             :input-request llm-test--input-request
             :pending-display llm-test--pending-display
             :selection-active
             (with-current-buffer (window-buffer (selected-window))
              (if (and (not (bound-and-true-p isearch-mode))
                      (not llm-test--input-request)
                      (or overriding-local-map overriding-terminal-local-map))
                 t json-false))
             :selection-controls
             (with-current-buffer (window-buffer (selected-window))
              (let ((controls (make-hash-table :test 'equal))
                   (map (or overriding-terminal-local-map overriding-local-map)))
               (when (and map (not (bound-and-true-p isearch-mode)))
                 (map-keymap
                  (lambda (event command)
                    (when (and (symbolp command) (commandp command))
                      (puthash (key-description (vector event))
                               (symbol-name command) controls)))
                  map))
               controls))
             :key-bindings
             (let ((bindings (make-hash-table :test 'equal)))
               (dolist (key (unless llm-test--input-request
                              llm-test--observed-keys))
                 (let ((command
                        (with-current-buffer (window-buffer (selected-window))
                          (key-binding (kbd key) t))))
                   (when (symbolp command)
                     (puthash key (symbol-name command) bindings))))
               bindings)
             :minibuffer (if mini-win
                             (with-current-buffer (window-buffer mini-win)
                               (list :active t
                                     :prompt (or (minibuffer-prompt) \"\")
                                     :input (minibuffer-contents-no-properties)
                                     :point-index
                                     (- (window-point mini-win)
                                        (minibuffer-prompt-end))
                                     :input-length
                                     (length (minibuffer-contents-no-properties))
                                     :display
                                     (llm-test--window-contents-range
                                      mini-win (point-min) (point-max))))
                           (list :active nil))
             :isearch-active (with-current-buffer (window-buffer (selected-window))
                               (bound-and-true-p isearch-mode))
             :command-events (vconcat (reverse llm-test--command-events))
             :message msg)))))"
  "Elisp code to be loaded in the test Emacs to support frame state capture.")

(defconst llm-test--frame-state-elisp
  "(llm-test--capture-frame-state)"
  "Elisp expression that captures the full frame state as a JSON string.
Returns a JSON object with `windows' (array of window objects each
having buffer, mode, selected, point, lines) and `minibuffer'
\(object with active, and optionally prompt and input).")
(cl-defun llm-test--start-emacs (&key extra-load-path init-forms)
  "Start a fresh Emacs process for testing.
EXTRA-LOAD-PATH is a list of directories to add to the subprocess
`load-path'.

INIT-FORMS is a list of elisp forms to evaluate at startup.  Returns a
plist with :process, :server-name, :socket-dir, and :init-file."
  (let* ((server-name (format "llm-test-%d-%d"
                              (emacs-pid)
                              (cl-incf llm-test--server-name-counter)))
         (socket-dir (make-temp-file "llm-test-socket-" t))
         (init-file (make-temp-file "llm-test-init-" nil ".el"))
         (_ (with-temp-file init-file
              (insert (format "(setq server-socket-dir %S server-name %S)\n"
                              socket-dir server-name))
              ;; Disable native compilation to avoid noise in tests.
              (insert "(setq native-comp-deferred-compilation nil)\n")
              (insert llm-test--frame-state-helper-elisp "\n")
              (dolist (dir extra-load-path)
                (insert (format "(add-to-list 'load-path %S)\n" dir)))
              (dolist (form init-forms)
                (insert (format "%S\n" form)))))
         (process (start-process
                   (format "llm-test-emacs-%s" server-name)
                   (format " *llm-test-emacs-%s*" server-name)
                   llm-test-emacs-executable
                   "-Q"
                   "-l" init-file
                   (format "--daemon=%s" server-name))))
    ;; Wait for the daemon to be ready by polling for the socket file.
    (let ((deadline (+ (float-time) llm-test-timeout))
          (socket-file (expand-file-name server-name socket-dir)))
      (while (and (< (float-time) deadline)
                  (not (file-exists-p socket-file)))
        (sit-for 0.1))
      (unless (file-exists-p socket-file)
        (when (process-live-p process)
          (kill-process process))
        (error "Timed out waiting for test Emacs daemon to start")))
    ;; Set the frame dimensions so that window-based visibility queries
    ;; return meaningful results in the daemon.
    (let ((frame-info (list :process process
                            :server-name server-name
                            :socket-dir socket-dir
                            :init-file init-file)))
      (llm-test--eval-in-emacs
       frame-info
       (format "(set-frame-size (selected-frame) %d %d)"
               llm-test-frame-width llm-test-frame-height))
      frame-info)))

(defun llm-test--wrap-eval-with-tempfile (sexp tempfile)
  "Return elisp that evaluate SEXP and writes the printed result to TEMPFILE.

Used to work around an Emacs server bug: `server-reply-print' chunks
its responses by *character* count even though `server-msg-size' is a
*byte* budget, so long replies that contain multibyte characters
overflow emacsclient's read buffer mid-stream.  emacsclient then
prints `*ERROR*: Unknown message: …' lines into the response, losing
data.  Routing the result through a temp file means the only thing
the protocol has to carry is the success/failure marker, which is
small and pure ASCII.

The wrapped form writes either the `pp'-printed result or, on error,
a single line beginning with `LLM-TEST-ERROR: ' followed by the error
message.  It returns t on success and the symbol `llm-test-error' on
failure so the caller can fall back on the marker if reading the file
fails."
  (format "(condition-case llm-test--err
              (let ((llm-test--result (progn %s)))
                (with-temp-file %S
                  (let ((coding-system-for-write 'utf-8)
                        (standard-output (current-buffer))
                        (print-length nil)
                        (print-level nil)
                        (print-escape-newlines nil)
                        (print-escape-nonascii nil))
                    (pp llm-test--result)))
                t)
            (error
             (ignore-errors
               (with-temp-file %S
                 (let ((coding-system-for-write 'utf-8))
                   (insert \"LLM-TEST-ERROR: \"
                           (error-message-string llm-test--err)))))
             'llm-test-error))"
          sexp tempfile tempfile))

(defun llm-test--read-eval-tempfile (tempfile)
  "Read TEMPFILE as UTF-8 and return its trimmed contents.
Signals an error if the file is missing, empty, or contains an
`LLM-TEST-ERROR:' marker."
  (unless (file-exists-p tempfile)
    (error "Eval result file %s was not written" tempfile))
  (let ((content (with-temp-buffer
                   (let ((coding-system-for-read 'utf-8))
                     (insert-file-contents tempfile))
                   (string-trim (buffer-string)))))
    (when (string-empty-p content)
      (error "Eval result file %s is empty" tempfile))
    (if (string-prefix-p "LLM-TEST-ERROR: " content)
        (error "%s" (substring content (length "LLM-TEST-ERROR: ")))
      content)))

(defun llm-test--eval-in-emacs (emacs-info sexp)
  "Evaluate SEXP in the test Emacs process described by EMACS-INFO.
SEXP should be a string of elisp to evaluate.
Returns the printed result as a string.  Times out after
`llm-test-timeout' seconds.

Uses `call-process' to avoid processing other async events (like
LLM API responses) while waiting, which would cause re-entrant
callbacks.

Routes the result through a host-side temp file rather than through
emacsclient's reply protocol — see
`llm-test--wrap-eval-with-tempfile' for the rationale."
  (let* ((server-name (plist-get emacs-info :server-name))
         (socket-dir (plist-get emacs-info :socket-dir))
         (tempfile (make-temp-file "llm-test-eval-result-"))
         (wrapped (llm-test--wrap-eval-with-tempfile sexp tempfile)))
    (unwind-protect
        (with-temp-buffer
          (let ((exit-code
                 (call-process "emacsclient" nil t nil
                               (format "--socket-name=%s"
                                       (expand-file-name server-name socket-dir))
                               "--eval" wrapped)))
            (unless (= exit-code 0)
              (error "Emacsclient eval failed (exit %d): %s"
                     exit-code (string-trim (buffer-string))))
            (llm-test--read-eval-tempfile tempfile)))
      (ignore-errors (delete-file tempfile)))))

(defun llm-test--eval-in-emacs-async (emacs-info sexp)
  "Evaluate SEXP in the test Emacs process described by EMACS-INFO.
SEXP should be a string of elisp to evaluate.
Returns a `futur' that resolves to the printed result, or signals
an error if emacsclient fails.  Unlike `llm-test--eval-in-emacs',
this does not block the Emacs event loop.

Uses the same temp-file side channel as `llm-test--eval-in-emacs'."
  (let* ((server-name (plist-get emacs-info :server-name))
         (socket-dir (plist-get emacs-info :socket-dir))
         (tempfile (make-temp-file "llm-test-eval-result-"))
         (wrapped (llm-test--wrap-eval-with-tempfile sexp tempfile))
         (buf (generate-new-buffer " *llm-test-eval*" t))
         (cleanup (lambda ()
                    (ignore-errors (delete-file tempfile))
                    (when (buffer-live-p buf) (kill-buffer buf)))))
    (futur-let*
        ((exit-code <- (futur-process-call
                        "emacsclient" nil buf nil
                        (format "--socket-name=%s"
                                (expand-file-name server-name socket-dir))
                        "--eval" wrapped)))
      (let ((stdout (when (buffer-live-p buf)
                      (with-current-buffer buf
                        (string-trim (buffer-string))))))
        (cond
         ((/= exit-code 0)
          (funcall cleanup)
          (futur-failed
           (list 'error
                 (format "Emacsclient eval failed (exit %d): %s"
                         exit-code (or stdout "")))))
         (t
          (condition-case err
              (let ((result (llm-test--read-eval-tempfile tempfile)))
                (funcall cleanup)
                (futur-done result))
            (error
             (funcall cleanup)
             (futur-failed (list 'error (error-message-string err)))))))))))

(defun llm-test--stop-emacs (emacs-info)
  "Stop the test Emacs process described by EMACS-INFO."
  (let* ((server-name (plist-get emacs-info :server-name))
         (socket-dir (plist-get emacs-info :socket-dir))
         (init-file (plist-get emacs-info :init-file))
         (process (plist-get emacs-info :process)))
    (ignore-errors
      (call-process "emacsclient" nil nil nil
                    (format "--socket-name=%s"
                            (expand-file-name server-name socket-dir))
                    "--eval" "(kill-emacs)"))
    (when (process-live-p process)
      (delete-process process))
    (ignore-errors
      (delete-directory socket-dir t))
    (when init-file
      (ignore-errors
        (delete-file init-file)))))

;;; Agent Tools and Loop

(defcustom llm-test-max-iterations 100
  "Maximum number of agent iterations before forcing a timeout failure."
  :type 'integer
  :group 'llm-test)

(defcustom llm-test-debug nil
  "When non-nil, log each tool call and its result.
If set to t, logs to *Messages*.
If set to \\='file, logs to a temporary file and prints its location.
If nil, check `llm-test-debug-environment-variable'."
  :type '(choice (const :tag "Off" nil)
                 (const :tag "Messages" t)
                 (const :tag "Temporary file" file))
  :group 'llm-test)

(defcustom llm-test-debug-environment-variable "LLM_TEST_DEBUG"
  "Environment variable to check for debug mode when `llm-test-debug` is nil.
If the variable is set to \"file\", logs to a temporary file.
If set to any other non-empty value, logs to *Messages*."
  :type 'string
  :group 'llm-test)

(defun llm-test--resolve-debug ()
  "Resolve the debug mode from `llm-test-debug` or the environment."
  (or llm-test-debug
      (let ((env-val (getenv llm-test-debug-environment-variable)))
        (cond
         ((null env-val) nil)
         ((string= env-val "file") 'file)
         ((not (string= env-val "")) t)
         (t nil)))))


(defvar llm-test--current-debug-file nil
  "The file where debug logs are currently being written.")

(defvar llm-test--start-time nil
  "The `float-time' when the current test started, for elapsed timestamps.")

(defun llm-test--log (format-string &rest args)
  "Log FORMAT-STRING with ARGS, based on `llm-test-debug' or environment.
Each line is prefixed with the elapsed time since `llm-test--start-time'."
  (let* ((debug (llm-test--resolve-debug))
         (elapsed (if llm-test--start-time
                      (- (float-time) llm-test--start-time)
                    0.0))
         (raw (apply #'format format-string args))
         (prefix (format "[+%.1fs] " elapsed))
         (msg (concat prefix raw)))
    (when debug
      (message "llm-test: %s" msg))
    (when llm-test--current-debug-file
      (with-temp-buffer
        (insert msg)
        (newline)
        (append-to-file (point-min) (point-max) llm-test--current-debug-file)))))

(defcustom llm-test-max-tool-result-length 2000
  "Maximum character length for a tool result returned to the LLM.
Results longer than this are truncated with a notice.  This prevents
large return values (e.g. struct representations) from bloating the
conversation context and causing API timeouts."
  :type 'integer
  :group 'llm-test)


(defun llm-test--capture-frame-state-async (emacs-info)
  "Capture the current frame state of the test Emacs as a JSON string.
EMACS-INFO is the plist from `llm-test--start-emacs'.
Returns a futur that resolves to the JSON string."
  (futur-bind
   (llm-test--eval-in-emacs-async emacs-info llm-test--frame-state-elisp)
   (lambda (result)
     (futur-done (condition-case nil (read result) (error result))))
   (lambda (err)
     (futur-done (format "{\"error\": \"%s\"}" err)))))

(defun llm-test--truncate-result (result)
  "Truncate RESULT string if it exceeds `llm-test-max-tool-result-length'."
  (if (and (stringp result)
           (> (length result) llm-test-max-tool-result-length))
      (concat (substring result 0 llm-test-max-tool-result-length)
              "\n... [truncated]")
    result))

(defun llm-test--pretty-json (value)
  "Pretty-print VALUE as JSON.
VALUE may be a JSON string or an already-parsed Elisp object."
  (condition-case nil
      (let ((json-encoding-pretty-print t)
            (parsed (if (stringp value)
                        (json-read-from-string value)
                      value)))
        (json-encode parsed))
    (error (format "%S" value))))

(defun llm-test--wrap-tool-fn (name fn emacs-info)
  "Wrap tool function FN with debug logging, truncation, and frame state.
NAME is the tool name for logging.  EMACS-INFO is the subprocess plist
used to capture frame state after each call.
FN is an async tool function that takes a callback as its first argument.
The returned wrapper is also async (takes callback as first arg)."
  (lambda (callback &rest args)
    (let ((start-time (float-time)))
      (llm-test--log "[Tool Call: %s]\n  Args: %S" name args)
      (apply fn
             (lambda (raw-result)
               (llm-test--log "[Tool Result: %s (%.1fs)]\n  Result: %s"
                              name
                              (- (float-time) start-time)
                              (truncate-string-to-width
                               (format "%s" raw-result) 500))
               (futur-bind
                (llm-test--capture-frame-state-async emacs-info)
                (lambda (frame-state)
                  (let* ((pretty-state (llm-test--pretty-json frame-state))
                         (result
                          (llm-test--truncate-result
                           (format "%s\n\nFrame state:\n%s"
                                   raw-result frame-state))))
                    (llm-test--log "[Frame State after %s]\n%s"
                                   name pretty-state)
                    (funcall callback result)
                    (futur-done nil)))
                (lambda (err)
                  (llm-test--log "[Frame State FAILED for %s]: %S"
                                 name err)
                  (funcall callback raw-result)
                  (futur-done nil))))
             args))))

(defconst llm-test--reserved-key-names
  '("RET" "SPC" "TAB" "ESC" "DEL" "BS" "NUL" "LFD"
    "BACKSPACE" "RETURN" "ESCAPE" "INSERT"
    "HOME" "END" "UP" "DOWN" "LEFT" "RIGHT" "PRIOR" "NEXT")
  "Token names that the kbd parser treats as named keys, not literal text.")

(defun llm-test--key-token-text-p (token)
  "Return non-nil if TOKEN should be treated as literal text by `send-keys'.
Returns nil if TOKEN looks like a kbd-notation key (modifier prefix,
angle-bracketed function key, reserved key name, or single character)."
  (and (> (length token) 1)
       (not (string-match-p "\\`[CSAHMs]-" token))
       (not (string-match-p "\\`<.*>\\'" token))
       (not (member token llm-test--reserved-key-names))))

(defun llm-test--rewrite-key-sequence (keys)
  "Rewrite KEYS so spaces between literal-text tokens become real spaces.

The kbd parser treats every space as a token separator and discards
literal spaces, so a phrase like \"do taxes RET\" parses as the keys
\"d o t a x e s RET\" — with the space between \"do\" and \"taxes\"
silently dropped.  This helper inserts an explicit \"SPC\" token between
each pair of adjacent literal-text tokens so the parsed key sequence
preserves the intended spacing.  Tokens that look like kbd notation
\(modifier chords, function keys, reserved key names, single
characters) are left untouched, so existing call sites such as
`M-x ekg-org-view RET' continue to work."
  (let* ((tokens (split-string keys "[ \t\n]+" t))
         (result nil)
         (prev-text nil))
    (dolist (token tokens)
      (let ((is-text (llm-test--key-token-text-p token)))
        (when (and is-text prev-text)
          (push "SPC" result))
        (push token result)
        (setq prev-text is-text)))
    (mapconcat #'identity (nreverse result) " ")))

(defun llm-test--user-command-p (name)
  "Return non-nil when NAME denotes a user command rather than Lisp execution."
  (and (stringp name)
       (string-match-p "\\`[[:alnum:]-]+\\'" name)
       (not (string-match-p
             "\\`\\(?:\\(?:pp-\\)?eval-\\|ielm\\'\\|load-file\\'\\)"
             name))))

(defun llm-test--make-tools (emacs-info suggestions)
  "Create the list of `llm-tool' structs for the test agent.
EMACS-INFO is the plist from `llm-test--start-emacs'.
SUGGESTIONS is a list (mutated by reference) that accumulates
improvement suggestions from the agent."
  (list
   (make-llm-tool
    :function (lambda (callback text)
                (futur-bind
                 (llm-test--eval-in-emacs-async
                  emacs-info
                  (format "(with-current-buffer (window-buffer (selected-window))
                             (if (active-minibuffer-window)
                                 (llm-test--paste-minibuffer-text %S)
                               (execute-kbd-macro %S))
                             \"Text inserted\")" text text))
                 (lambda (result)
                   (funcall callback result)
                   (futur-done nil))
                 (lambda (err)
                   (funcall callback (format "ERROR: %s" err))
                   (futur-done nil))))
    :name "type-text"
    :async t
    :description "Type literal text into the current buffer at point. Use this for entering paragraphs, sentences, or any strings where spaces and characters should be preserved exactly as-is."
    :args (list (list :name "text" :type 'string
                      :description "The literal text to type.")))

   (make-llm-tool
    :function (lambda (callback command)
                (unless (llm-test--user-command-p command)
                  (error "Lisp evaluation must be supplied in initial setup"))
                (futur-bind
                 (llm-test--eval-in-emacs-async
                  emacs-info
                  (format
                   "(progn
                      (run-at-time 0 nil
                        (lambda ()
                          (with-current-buffer
                              (window-buffer (selected-window))
                            (call-interactively (intern %S)))))
                      \"Command scheduled\")"
                   command))
                 (lambda (result)
                   (funcall callback result)
                   (futur-done nil))
                 (lambda (err)
                   (funcall callback (format "ERROR: %s" err))
                   (futur-done nil))))
    :name "run-command"
    :async t
    :description "Run an Emacs interactive command by name in the currently
selected window's buffer.  This is equivalent to the user typing
`M-x COMMAND RET' but without going through the minibuffer.

Use this when you know the exact command name — it is more reliable
than typing it through `send-keys' with `M-x', since it avoids
minibuffer completion issues and typos.

Like send-keys, this is non-blocking: the command is scheduled and
may not have executed before the frame state is captured.  Call
sleep with 0 seconds afterwards to get a fresh snapshot.

If the command reads input from the minibuffer (e.g. a file name or
search string), the minibuffer will become active and you should
answer it with `type-text' or `send-keys'."
    :args (list (list :name "command" :type 'string
                      :description "The Emacs command name (e.g. \"ekg-org-view\", \"save-buffer\").")))

   (make-llm-tool
    :function (lambda (callback keys)
                (futur-bind
                 (llm-test--eval-in-emacs-async
                  emacs-info
                  (format
                   "(progn
                      (setq unread-command-events
                            (append unread-command-events
                                    (listify-key-sequence (kbd %S))))
                      (format \"Keys queued (%%s pending)\"
                              (length unread-command-events)))"
                   (llm-test--rewrite-key-sequence keys)))
                 (lambda (result)
                   (funcall callback result)
                   (futur-done nil))
                 (lambda (err)
                   (funcall callback
                            (format "ERROR: %s" err))
                   (futur-done nil))))
    :name "send-keys"
    :async t
    :description "Send a key sequence to the test Emacs, as if typed by a user.
Use Emacs key notation (e.g. \"C-x C-f\", \"M-x\", \"RET\").

The input is parsed as space-separated tokens.  Tokens that look like
kbd notation — modifier chords (\"C-c\", \"M-x\"), function keys
(\"<f1>\", \"<up>\"), reserved names (\"RET\", \"SPC\", \"TAB\",
\"ESC\", \"DEL\", \"BACKSPACE\", arrow names, etc.), and single
characters — are dispatched as keys.  Multi-character word tokens are
typed literally, and a literal space character is inserted between
each pair of adjacent word tokens so phrases survive intact.

Examples:
- \"M-x ekg-org-view RET\"   -> M-x, type \"ekg-org-view\", RET
- \"do taxes RET\"           -> type \"do taxes\", RET
- \"C-x C-f /tmp/foo RET\"   -> C-x C-f, type \"/tmp/foo\", RET
- \"H e l l o SPC w o r l d\"-> single-char keys with explicit SPC

For typing long paragraphs of literal text, prefer the `type-text'
tool.

This is non-blocking: it queues the keys and returns immediately.
The keys are processed by the Emacs command loop after this call
returns.  The frame state in the response may not yet reflect the
effect of the keys; call sleep with 0 seconds to get an updated
frame state if needed.

If a key triggers a command that prompts for input (completing-read,
read-string, etc.), the minibuffer will become active, which will be
visible in the frame state.  Call send-keys again with the response
\(e.g. \"DONE RET\").  The keys are fed directly into the active
prompt."
    :args (list (list :name "keys" :type 'string
                      :description "Key sequence in Emacs notation.")))

   (make-llm-tool
    :function (lambda (callback seconds)
                (let ((secs (max 0.1 (min (float seconds) 60))))
                  (run-at-time secs nil
                               (lambda ()
                                 (funcall callback
                                          (format "Slept %.1f seconds" secs))))))
    :name "sleep"
    :async t
    :description "Pause for the given number of seconds before returning.
Use this when waiting for an asynchronous operation (e.g. an agent
spawned by a command) to make progress.  The frame state in the
response is captured AFTER the sleep, so it will reflect any changes
that occurred during the wait.  Maximum 60 seconds per call."
    :args (list (list :name "seconds" :type 'number
                      :description "Number of seconds to sleep (max 60).")))

   (make-llm-tool
    :function (lambda (callback suggestion)
                (nconc suggestions (list suggestion))
                (funcall callback
                         (format "Suggestion recorded: %s" suggestion)))
    :name "suggest-improvement"
    :async t
    :description "Record a suggestion for improving the UI or behavior of the
package under test.  This does NOT affect the pass/fail verdict — call it
whenever you notice something that could be better (confusing labels,
missing feedback, awkward key bindings, poor layout, etc.).  You may call
this zero or more times during a test."
    :args (list (list :name "suggestion" :type 'string
                      :description "A description of the improvement you suggest.")))

   (make-llm-tool
    :function (lambda (callback reason)
                (funcall callback (format "PASS: %s" reason)))
    :name "pass-test"
    :async t
    :description "Signal that the current test has PASSED.  Call this when you have verified the expected outcome."
    :args (list (list :name "reason" :type 'string
                      :description "Explanation of why the test failed.")))

   (make-llm-tool
    :function (lambda (callback reason)
                (funcall callback (format "FAIL: %s" reason)))
    :name "fail-test"
    :async t
    :description "Signal that the current test has FAILED.  Call this when the observed behavior does not match expectations."
    :args (list (list :name "reason" :type 'string
                      :description "Explanation of why the test failed.")))))

(defun llm-test--apply-tool-wrapping (tools emacs-info)
  "Wrap each tool in TOOLS with truncation, debug logging, and frame state.
EMACS-INFO is the subprocess plist used to capture frame state."
  (dolist (tool tools)
    (setf (llm-tool-function tool)
          (llm-test--wrap-tool-fn (llm-tool-name tool)
                                  (llm-tool-function tool)
                                  emacs-info)))
  tools)

(defconst llm-test--system-prompt
  "You are an Emacs test agent.  You are given a test description in natural \
language and you must execute it step by step in a fresh Emacs process using \
the provided tools.

Every tool response includes a \"Frame state\" section at the end, which is a \
JSON snapshot of the entire Emacs frame.  The JSON has this structure:

{
  \"selected-window\": {\"number\": <int>, \"buffer\": \"<buffer name>\"},
  \"windows\": [
    {
      \"number\": <int>,
      \"buffer\": \"<buffer name>\",
      \"mode\": \"<major mode>\",
      \"minor-modes\": [\"<active minor mode>\", ...],
      \"point\": <integer>,
      \"lines\": [\"<visual line 1>\", \"<visual line 2>\", ...],
      \"header-line\": \"<header line text>\"  // only when present
    }
  ],
  \"minibuffer\": {
    \"active\": true/false,
    \"prompt\": \"<prompt text>\",   // only when active
    \"input\": \"<input so far>\"    // only when active
  },
  \"message\": \"<echo area message>\" or null
}

The top-level \"selected-window\" tells you which window currently has focus \
(by number and buffer name).  Any keys or commands you send will act on that \
window.  If it is not the window you need, switch to the right one before \
continuing (e.g. run-command \"switch-to-buffer\" or send-keys \"C-x b\").  \
Note that the same buffer can appear in multiple windows.

The \"message\" field contains the current echo-area message (if any).  \
Messages often contain important hints such as available keybindings, \
mode instructions, or status updates.  Always read the message — it may \
tell you what keys to press next.

The per-window \"header-line\" field, when present, contains the text shown \
in the header line at the top of that window.  Header lines often display \
contextual information such as column names, navigation breadcrumbs, or \
mode-specific status.  Not all windows have a header line.

The window \"lines\" field is an array of strings, each representing a single \
visual line on the screen.  If a long line of text is wrapped by Emacs \
(e.g. via visual-line-mode or auto-fill-mode), it will appear as multiple \
entries in the \"lines\" array.  This represents exactly what a human \
looking at the Emacs frame would see.

Important rules:
- Always call exactly one of pass-test or fail-test before finishing.
- Use only interactive commands, keys, and literal input. Programmatic setup \
 must be supplied before the run through init-forms. Never evaluate Lisp through \
 M-:, eval commands, ielm, or other indirect routes.
- Use run-command to call an Emacs command by name (e.g. run-command \
\"ekg-org-view\").  This is more reliable than typing \"M-x command-name RET\" \
via send-keys and should be preferred when you know the command name.
- Use type-text for typing strings of text (sentences, paragraphs) into the \
buffer or minibuffer.  This preserves spaces and special characters.
- Use send-keys for key sequences such as RET, TAB, C-c C-c, or single-key \
commands.  Spaces between multi-character word tokens are preserved \
automatically, but prefer type-text for longer text input.
- send-keys is non-blocking: the keys may not be processed before the frame \
state is captured.  Call sleep with 0 seconds if you need a fresh snapshot.
- Do not batch send-keys across UI state transitions such as opening the \
minibuffer, entering an insertion mode, or waiting for a prompt.  Send a small \
action, refresh, then respond to what is visible.
- When the minibuffer is active (visible in the frame state), respond to the \
prompt appropriately: for read-string/completing-read style prompts, send the \
input and RET; for single-key prompts such as y-or-n-p, send just the single \
key.
- Emacs navigation basics (use these via send-keys or run-command as needed):
  * Switch to a buffer: run-command \"switch-to-buffer\" then type-text the \
buffer name and send RET.  Or use send-keys with \"C-x b\" then the name \
and RET.
  * Switch windows: send-keys \"C-x o\" cycles between visible windows.
  * Go to beginning/end of buffer: send-keys \"M-<\" or \"M->\".
  * Move by line: send-keys \"C-n\" (next) or \"C-p\" (previous).
  * Always check \"selected-window\" at the top of the frame state to know \
which window has focus.  If a command opened a popup or result buffer that \
stole focus, switch back to the buffer you need before continuing.
- Trust the commands and keybindings named in the test description and setup. \
Do not inspect keymaps, run describe-mode/describe-function, or open help \
buffers unless the test explicitly asks for that or the instructed action has \
already failed more than once.
- The frame state reports visible text, including display properties and \
 overlays. Off-screen or hidden text is not visible. A newline at the end of a \
 lines entry is a buffer newline; adjacent entries without newlines are visual \
 wrapping. Use this evidence to verify contents and layout. Do not infer hidden \
 state. If an assertion needs unavailable evidence, report the limitation.
- If an operation returns an error, try to understand why and report it \
via fail-test.
- Never try to mock or simulating anything that isn't working.  If you get a \
failure, let it fail without trying to work around it.
- Be efficient: prefer performing the requested action and checking the result \
over exploratory introspection.  After performing an action, check the frame \
state that came back — if it already confirms the expected outcome, you MUST \
call pass-test or fail-test immediately in the same turn without making any \
additional tool calls.
- If you seem blocked after one or two reasonable recovery attempts, call \
fail-test with the blocker instead of continuing to probe indefinitely.
- Report the truth of each original assertion, independent of whether the test \
expects a failure. An assertion that is false must call fail-test; do not change \
the assertion or report pass merely because its failure was predicted. \
- Be thorough: verify the actual state, don't assume operations succeeded.
- If you notice anything about the UI or behavior that could be improved \
(confusing text, poor layout, missing feedback, awkward workflow), call \
suggest-improvement to record it.  This is independent of pass/fail."
  "System prompt for the LLM test agent.")

(cl-defstruct llm-test-result
  "The result of running a single test."
  passed-p reason suggestions)

(defun llm-test--decision-key-actions (emacs-info)
  "Return bound key actions in the selected buffer of EMACS-INFO."
  (read
   (llm-test--eval-in-emacs
    emacs-info
    "(with-current-buffer (window-buffer (selected-window))
       (let ((actions nil)
           (seen (make-hash-table :test 'equal))
           (seen-commands (make-hash-table :test 'eq))
           (maps (current-active-maps t)))
       (dolist (map maps)
         (unless (eq map global-map)
           (dolist (entry (accessible-keymaps map))
             (map-keymap
              (lambda (event binding)
                (when (and (symbolp binding) (commandp binding)
                           (not (memq binding '(self-insert-command
                                                 undefined ignore)))
                           (< (length actions) 180))
                  (let ((key (key-description
                              (vconcat (car entry) (vector event)))))
                    (unless (or (gethash key seen)
                                (gethash binding seen-commands)
                                (string-match-p \"[^ -~]\" key)
                                (string-match-p \"\\\\.\\\\.\" key)
                                (string-prefix-p \"<menu-bar>\" key)
                                (string-prefix-p \"<tool-bar>\" key)
                                (string-prefix-p \"<remap>\" key))
                      (puthash key t seen)
                      (puthash binding t seen-commands)
                      (push (cons key (symbol-name binding)) actions)))))
              (cdr entry)))))
       (dolist (key '(\"C-x b\" \"C-x C-b\" \"C-x C-f\" \"C-x k\" \"C-x o\"
                      \"C-x 0\" \"C-x 1\" \"C-x 2\" \"C-x 3\"
                      \"M-x\" \"C-h m\" \"C-h f\" \"C-h k\" \"C-h b\" \"C-g\" \"C-x u\" \"C-/\"
                      \"RET\" \"TAB\" \"DEL\" \"C-a\" \"C-e\"
                      \"C-n\" \"C-p\" \"C-f\" \"C-b\"
                      \"C-s\" \"C-r\" \"C-k\" \"C-w\" \"C-y\"
                      \"M-<\" \"M->\"))
         (let ((command (key-binding (kbd key))))
           (when (and (symbolp command) (commandp command)
                      (not (gethash key seen))
                      (not (gethash command seen-commands)))
             (puthash command t seen-commands)
             (push (cons key (symbol-name command)) actions))))
       (nreverse actions)))")))

(defun llm-test--decision-literals (instructions)
  "Return distinct quoted literal strings from INSTRUCTIONS."
  (let ((start 0) (values nil))
    (while (string-match "\"\\([^\"\n]+\\)\"" instructions start)
      (let ((value (match-string 1 instructions)))
        (when (and (< (length value) 200)
                   (not (member value values)))
          (push value values)))
      (setq start (match-end 0)))
    (nreverse values)))

(defun llm-test--decision-named-commands (instructions)
  "Find interactive mode commands explicitly named in INSTRUCTIONS."
  (let ((start 0) (commands nil))
    (while (string-match "\\b[[:word:]-]+-mode\\b" instructions start)
      (let* ((name (match-string 0 instructions))
             (symbol (intern name)))
        (when (and (commandp symbol) (not (memq symbol commands)))
          (push symbol commands)))
      (setq start (match-end 0)))
    (nreverse commands)))

(defun llm-test--decision-pending-setup (commands _history state)
  "Return setup COMMANDS still pending in observed frame STATE."
  (let* ((frame (json-parse-string state :object-type 'alist
                                   :array-type 'list))
         (selected (alist-get "selected-window" frame nil nil #'string=))
         (number (alist-get "number" selected nil nil #'string=))
         (window (seq-find
                  (lambda (item)
                    (equal (alist-get "number" item nil nil #'string=)
                           number))
                  (alist-get "windows" frame nil nil #'string=)))
         (mode (alist-get "mode" window nil nil #'string=))
         (minor-modes (alist-get "minor-modes" window nil nil #'string=)))
    (seq-remove
     (lambda (command)
       (cond
        ((string-prefix-p "Major mode" (or (documentation command t) ""))
         (equal mode (symbol-name command)))
        (t (member (if (eq command 'auto-fill-mode)
                       "auto-fill-function"
                     (symbol-name command))
                   minor-modes))))
     commands)))

(defun llm-test--decision-actions (emacs-info instructions &optional plan)
  "Build decision actions for EMACS-INFO and INSTRUCTIONS.
When PLAN is non-nil, use its proposed input instead of sample input."
  (let ((actions nil))
    (dolist (binding (llm-test--decision-key-actions emacs-info))
      (push (list 'key (car binding)
                  (format "Press %s (%s)" (car binding) (cdr binding)))
            actions))
    (dolist (literal (unless plan (llm-test--decision-literals instructions)))
      (push (list 'text literal (format "Type literal text %S" literal))
            actions))
    (when (and (not plan) (string-match-p "\\bsome text\\b" instructions))
      (push (list 'text "sample text" "Type sample text") actions))
    (when (and (not plan)
               (string-match "longer than \\([0-9]+\\) characters"
                             instructions))
      (let ((minimum (string-to-number (match-string 1 instructions))))
        (when (< minimum 2000)
          (let ((sample ""))
            (while (<= (length sample) (+ minimum 20))
              (setq sample
                    (concat sample
                            "This sentence demonstrates how Emacs displays a long line. ")))
            (setq sample (string-trim-right sample))
            (push (list 'text sample
                        (format
                         "Type a sample sentence longer than %d characters"
                         minimum))
                  actions)))))
    (dolist (command (llm-test--decision-named-commands instructions))
      (push (list 'command command (format "Run %s" command)) actions))
    (dolist (action plan)
      (unless (seq-some (lambda (existing)
                          (equal (seq-take existing 2) (seq-take action 2)))
                        actions)
        (push action actions)))
    (nreverse actions)))

(defun llm-test--canonical-key (value)
  "Return canonical Emacs key notation for VALUE, including common key names."
  (key-description
   (kbd (pcase (downcase value)
          ((or "enter" "return") "RET")
          ("tab" "TAB") ("space" "SPC")
          ("escape" "ESC") ("backspace" "DEL")
          (_ value)))))

(defun llm-test--parse-action-plan
    (response &optional _setup preserve-actions operations-only)
  "Validate RESPONSE as instructions and a bounded user action catalog.
SETUP is reserved for compatibility.
PRESERVE-ACTIONS keeps repeated operations.
OPERATIONS-ONLY allows an internal stage catalog without assertions."
  (setq response (string-trim response))
  (when (string-match "\\`\x60\x60\x60\\(?:json\\)?[[:space:]]*\\(\\(?:.\\|\n\\)*?\\)[[:space:]]*\x60\x60\x60\\'"
                      response)
    (setq response (match-string 1 response)))
  (let* ((object (json-parse-string response :object-type 'alist
                                    :array-type 'list :false-object nil))
         (instructions (alist-get "instructions" object nil nil #'string=))
         (items (alist-get "actions" object nil nil #'string=))
         actions)
    (if (alist-get "stages" object nil nil #'string=)
        (llm-test--parse-stage-plan object)
      (progn
	(unless (and (stringp instructions) (< 0 (length instructions) 8001)
                     (listp items) (< (if operations-only -1 0) (length items) 25))
	  (error "Plan requires instructions and 1 to 24 actions"))
	(dolist (item items)
	  (let ((kind (alist-get "kind" item nil nil #'string=))
		(value (alist-get "value" item nil nil #'string=))
		(description (alist-get "description" item nil nil #'string=)))
            (when (member kind '("input" "buffer-input" "minibuffer-input"))
              (let ((context (alist-get "context" item nil nil #'string=)))
                (pcase context
                  ("buffer" (setq kind "buffer-input"))
                  ("minibuffer" (setq kind "minibuffer-input"))
                  (_ (when (equal kind "input")
                       (error "Input requires a buffer or minibuffer channel"))))))
            (when (and (equal kind "minibuffer-input") (stringp value))
              ;; Minibuffer replies are single-line data confirmed separately
              ;; with RET; trailing newlines pasted into a minibuffer corrupt
              ;; completion and value parsing.
              (setq value (replace-regexp-in-string "[\r\n]+\\'" "" value))
              (when (string-empty-p value)
                (error "Minibuffer input must contain non-newline text; use key RET to confirm")))
            ;; A key such as M-< is occasionally mislabeled as a command.
            ;; Only convert a real safe native binding, never arbitrary text.
            (when (and (equal kind "command") (stringp value)
                       (not (commandp (intern-soft value))))
              (let ((binding (condition-case nil
                                 (key-binding (kbd (llm-test--canonical-key value)))
                               (error nil))))
                (when (and (symbolp binding) (commandp binding)
                           (llm-test--user-command-p (symbol-name binding)))
                  (setq kind "key"))))
            ;; Some planners express a command and its minibuffer argument
            ;; using the command name as the kind.  Expand it into user actions.
            (when (and (stringp kind) (commandp (intern-soft kind))
                       (llm-test--user-command-p kind)
                       (stringp value) (< 0 (length value) 4001))
              (push (list 'command (intern kind) (format "Execute %s" kind)) actions)
              (push (list 'minibuffer-input value (format "Enter %s" value)) actions)
              (setq kind "key" value "RET" description "Confirm minibuffer input"))
            (unless (and (member kind
                                 (append '("key" "buffer-input" "minibuffer-input"
                                           "command" "verify" "fail" "judge")
                                         (when llm-test-free-decision-actions
                                           '("request-input" "wait" "progress"))))
			 (stringp value) (< 0 (length value) 4001)
			 (stringp description) (< 0 (length description) 501)
			 (or (not (equal kind "command"))
                             (llm-test--user-command-p value))
			 (or (not (equal kind "key"))
                             (condition-case nil (kbd value) (error nil))))
              (error "Invalid planned action: %S" item))
            (when (equal kind "key")
              (setq value (llm-test--canonical-key value)))
            (when (equal kind "wait")
              (unless (equal value "3")
                (error "Observation waits must have value 3"))
              (setq value 3))
            (push (list (intern kind)
			(if (equal kind "command") (intern value) value)
			description) actions)))
	(unless (or operations-only
                    (seq-some (lambda (a) (eq (car a) 'verify)) actions))
	  (error "Plan must contain at least one Verify assertion"))
	(list :instructions instructions :actions
              (if preserve-actions (nreverse actions)
		(delete-dups (nreverse actions))))))))

(defconst llm-test--action-plan-response-schema
  '(:type "object"
    :properties
    (:instructions (:type "string")
     :stages
     (:type "array"
      :items
      (:type "object"
       :properties
       (:goal (:type "string")
        :actions
        (:type "array"
         :items
         (:type "object"
          :properties
          (:kind (:type "string"
                  :enum ["command" "key" "buffer-input" "minibuffer-input"])
           :value (:type "string")
           :description (:type "string")
           :optional (:type "boolean")
           :context (:type "string"
                     :enum ["buffer" "minibuffer" "key-prompt"]))
          :required ["kind" "value" "description" "optional" "context"]
          :additionalProperties :false))
        :checks (:type "array" :minItems 1 :items (:type "string")))
       :required ["goal" "actions" "checks"]
       :additionalProperties :false)))
    :required ["instructions" "stages"]
    :additionalProperties :false)
  "Schema with operation kind enums and separate milestone assertions.")

(defun llm-test--planning-reference (emacs-info setup test)
  "Read native command help for SETUP and TEST from EMACS-INFO.
Load mode definitions without enabling modes or changing test buffers."
  (when emacs-info
    (let* ((modes (llm-test--decision-named-commands (concat setup "\n" test)))
           (code
            `(let ((modes ',modes) commands keys docs details)
               (dolist (mode modes)
                 (when (autoloadp (symbol-function mode))
                   (autoload-do-load (symbol-function mode) mode))
                 (when (commandp mode)
                   (push (symbol-name mode) commands)
                   (push (format "%s: %s" mode
                                 (truncate-string-to-width
                                  (or (documentation mode) "") 1200)) docs)))
               (dolist (map (cons
                            (current-global-map)
                            (delq nil
                                  (mapcar
                                   (lambda (mode)
                                     (let ((symbol (intern
                                                    (concat (symbol-name mode)
                                                            "-map"))))
                                       (when (boundp symbol)
                                         (symbol-value symbol)))) modes))))
                 (when (keymapp map)
                   (dolist (entry (accessible-keymaps map))
                     (map-keymap
                      (lambda (event binding)
                        (when (and (or (integerp event) (symbolp event))
                                   (symbolp binding) (commandp binding)
                                   (not (string-match-p
                                         "\\`\\(?:\\(?:pp-\\)?eval-\\|ielm\\'\\|load-file\\'\\)"
                                         (symbol-name binding))))
                          (let ((key (key-description
                                      (vconcat (car entry) (vector event)))))
                            (unless (string-match-p
                                     "mouse\\|wheel\\|drag\\|menu\\|tool-bar" key)
                              (push key keys)
                              (push (symbol-name binding) commands)
                              (unless (assq binding details)
                                (let ((doc (or (documentation binding) ""))
                                      (position 0) related)
                                  (while (and (< (length related) 3)
                                              (string-match
                                               "‘\\([[:alnum:]-]+\\)’"
                                               doc position))
                                    (let ((name (match-string 1 doc)))
                                      (setq position (match-end 0))
                                      (when (fboundp (intern-soft name))
                                        (push
                                         (format "%s: %s" name
                                                 (truncate-string-to-width
                                                  (or (documentation
                                                       (intern name)) "") 600))
                                         related))))
                                  (push (cons binding
                                              (concat doc "\nReferenced help:\n"
                                                      (mapconcat #'identity
                                                                 related "\n")))
                                        details)))
                              (unless (eq map (current-global-map))
                                (push (format "%s -> %s: %s" key binding
                                              (car (split-string
                                                    (or (documentation binding)
                                                        "") "\n"))) docs))))))
                      (cdr entry)))))
               ;; M-x also accepts interactive commands without key bindings.
               (mapatoms (lambda (symbol)
                           (when (commandp symbol)
                             (push (symbol-name symbol) commands))))
               (list :commands (delete-dups commands)
                     :keys (delete-dups
                            (append keys
                                    (cl-loop for code from 32 to 126
                                             collect
                                             (key-description (vector code)))))
                     :details details
                     :docs (mapconcat #'identity (delete-dups docs) "\n")))))
      (let* ((reference (read (llm-test--eval-in-emacs
                              emacs-info (prin1-to-string code))))
             (_filter-commands
              (progn
                (setf (plist-get reference :commands)
                      (seq-filter #'llm-test--user-command-p
                                  (plist-get reference :commands)))
                (setf (plist-get reference :details)
                      (seq-filter (lambda (entry)
                                    (llm-test--user-command-p
                                     (symbol-name (car entry))))
                                  (plist-get reference :details)))))
             (query (llm-test--help-words (concat setup " " test)))
             (ignored (append '("mode")
                              (mapcar (lambda (m)
                                        (car (split-string (symbol-name m) "-")))
                                      modes)))
             (query (seq-difference query ignored))
             (ranked
              (sort (mapcar
                     (lambda (entry)
                       (let* ((name (symbol-name (car entry)))
                              (first (car (split-string (cdr entry) "\n")))
                              (score (+ (* 4 (length
                                              (seq-intersection
                                               query (llm-test--help-words name))))
                                        (length (seq-intersection
                                                 query (llm-test--help-words
                                                        first))))))
                         (list score name (cdr entry))))
                     (plist-get reference :details))
                    (lambda (a b) (> (car a) (car b)))))
             (help (mapconcat
                    (lambda (entry)
                      (format "%s:\n%s" (nth 1 entry)
                              (truncate-string-to-width (nth 2 entry) 1200)))
                    (seq-take (seq-filter (lambda (e) (> (car e) 0)) ranked) 12)
                    "\n\n")))
        (setf (plist-get reference :docs)
              (concat (plist-get reference :docs)
                      "\n\nRelevant native help:\n" help))
        reference))))

(defun llm-test--help-words (text)
  "Return distinct informative words from TEXT for native help retrieval."
  (delete-dups
   (seq-filter (lambda (word) (> (length word) 2))
               (split-string (downcase text) "[^[:alnum:]]+" t))))

(defun llm-test--audit-action-plan (provider setup test plan)
  "Use PROVIDER to find defects in PLAN against SETUP and TEST.
An ambiguous audit still requires checks during execution."
  (let* ((print-escape-newlines t)
         (procedure (list :instructions (plist-get plan :instructions)
                          :stages (plist-get plan :stages)
                          :actions (plist-get plan :actions)))
         (context (format "Original setup:\n%s\nOriginal test:\n%s\nProposed procedure (input newlines are escaped):\n%S\nNative command help:\n%s\nA requested false assertion must remain false: preserve the original assertion, execute the actions, and let the check fail."
                          setup test procedure (plist-get plan :native-help)))
         (answers
          (llm-decide
           provider
           (list
            (make-llm-question-bool
             :name 'constraints
             :instructions "Does the plan preserve the original assertions and literal input constraints?"
             :true-description "No original assertion is weakened or replaced, and planned input obeys explicit constraints."
             :false-description "A concrete original assertion or input constraint is changed or violated.")
            (make-llm-question-bool
             :name 'coverage
             :instructions
             (if llm-test-free-decision-actions
                 "Do the ordered goals and assertions cover all requested setup, actions and expected results? Suggested operations can omit inputs only known after the UI opens: the agent can request them at runtime. Do not reject a faithful goal because its uncertain route is not fully scripted."
               "Does the plan include all explicitly requested setup, actions, prompt confirmations, and expected results?")
             :true-description "Every required part is included; equivalent user actions are allowed."
             :false-description "A specific required part is missing.")
            (make-llm-question-bool
             :name 'ordering
             :instructions "Does the chronological procedure preserve every explicit then, before, and after dependency in the original setup and test? Mode activation can change earlier command behavior, so do not reorder it past an explicit dependency."
             :true-description "Every specified prerequisite occurs before its dependent operation"
             :false-description "A concrete explicit ordering dependency is reversed")
            (make-llm-question-bool
             :name 'behavior
             :instructions
             (if llm-test-free-decision-actions
                 "Are the original requested operations compatible with native behavior? Requirements and routes are replaceable suggestions except explicitly source-named command/key invocations. Do not reject recoverable guidance because a guessed prompt, input channel or intermediate state may differ; reject a contradiction of the original specification or an unsafe operation."
               "Do the planned commands, prompt replies, and input formats agree with the native command help? Inspect delimiters, ordinary versus prefix-argument behavior, and conditional prompts.")
             :true-description "The procedure uses documented command effects and valid input formats"
             :false-description "A concrete operation or input format contradicts native help"))
           context))
         problems)
    (llm-test--log "[Plan audit context]\n%s" context)
    (dolist (answer answers)
      (let ((probability (and (llm-decision-bool-p (cdr answer))
                              (llm-decision-bool-confidence (cdr answer)))))
        (llm-test--log "[Plan audit] %s: %s" (car answer) probability)
        (when (and probability (<= probability 0.2))
          (push (pcase (car answer)
                  ('constraints
                   "Preserve every original assertion and input constraint exactly; remove contradictory input or checks")
                  ('coverage
                   "Include every required setup, operation, prompt confirmation and expected result")
                  ('ordering
                   "Preserve every explicit then/before/after dependency in the original setup and test; do not enable a mode before setup operations that the original requires first")
                  (_ "Correct the command behavior and input format using native help. Check delimiter syntax and whether a command really prompts; do not assume space-separated replies are valid"))
                problems))))
    (when problems (mapconcat #'identity problems "; "))))

(defconst llm-test--free-planning-instructions
  "Plan ordered outcome goals with replaceable user-action suggestions.
Return instructions and stages with goal, actions, checks and requirements.
Every check has text, source (original source-line IDs) and role. Role assertion
means a fact actually requested for verification in the original specification;
role progress means an inferred preparation checkpoint. Progress is advisory,
never a test verdict. Literal input instructions are not verification requests.
Cite the actual original assertion lines, including temporal clauses;
never cite a later operation to justify an earlier check. Preserve their order.
The controller shows those original words and does not defer an earlier
assertion until later named operations have happened.
The original setup and test are authoritative. Preserve every explicit action,
ordering dependency, literal constraint and assertion, including false assertions.
Assertion checks contain only originally requested assertions. Anticipated
prompts, navigation and other inferred intermediate states belong to progress
advice or an empty checks list, never original assertions.
Keep explicitly checked intermediate outcomes before subsequent mutations.
Each check preserves its ORIGINAL temporal meaning: whether something became
true earlier versus whether it is true at the final outcome. Prefer a separate
goal when the original explicitly checks a transient state before later input.
Never paraphrase an earlier event as an unconditional current-state assertion.
A setup or work-only goal has checks=[]; its original requested work still
needs actual completion evidence before proceeding.

Requirements are planner advice, not additional assertions or a fixed route.
Each has kind, value and source, citing the supplied original line IDs.
Only command/key identities explicitly named in the cited original source can
become hard invocation contracts. Do not invent mandatory keys to implement
ordinary-language operations. All other requirements describe provisional
navigation, input or UI expectations; they may be discarded or revised when
actual behavior differs. A wrong predicted prompt, channel or buffer identity
must not block a correct interaction. Original operations and checks cannot be
relaxed by changing this guidance. Supplied startup facts need no repeated work.
Kinds are selected-buffer, selected-buffer-prefix, selected-buffer-suffix,
mode-enabled, command, key, buffer-input, minibuffer-input and observed.
Use native symbols for modes and commands, exact literal values for input, and
observed for runtime values not yet known. Never invent a placeholder literal.
Source attribution documents your interpretation; it does not make guesses true.

Each suggested action has kind, value, description, optional and context.
Kinds: command (interactive name, no arguments), key (one native kbd binding),
input (exact literal; context buffer or minibuffer), request-input (declare a
value discoverable only at runtime; never types text). Context is buffer,
minibuffer or key-prompt. Wait (value=\"3\", context=buffer) is ONLY for real
asynchronous operations (such as subprocesses or network calls); never emit wait
for synchronous editing or verification.
Commands use context=buffer; minibuffer replies and RET confirmations use
context=minibuffer. Prompt replies and confirmations are conditional.
Supply separate input and confirmation choices for commands that prompt.
Input is data, not a keyboard event: minibuffer confirmation uses kind=key,
value=RET, never a newline input string. Do not append implicit RET to data.
For multi-line literal buffer text (outside lisp-interaction-mode), prefer one
kind=input, context=buffer action with literal \\n between lines rather than
splitting lines with kind=key, value=RET (which can trigger mode auto-indentation).
Every required setup mode (such as text-mode or org-mode) and interactive
command (such as switch-to-buffer, set-fill-column, or set-variable) must appear
in stage actions, not only in requirements.
When using switch-to-buffer to open a new test buffer, supply a buffer name
input before RET (empty RET selects read-only *Messages*); if the current
buffer is already writable and no separate buffer is required, configure it
directly.
Use native help for actual effects and input formats; spaces in completion
minibuffers can trigger completion rather than separate multiple values, so do
not assume multiple values are space-separated. Describe each action's concrete
purpose concisely without hedging (avoid caveats like \"adjust format if...\") so
the decision model can confirm valid replies or substitute equivalent actions.
Keep explicit requested bindings exact. Never generate evaluation or file-loading
commands, Elisp or numeric prefixes invented for navigation.
To set an Emacs variable or option interactively (even if the specification
shows setq or setq-local), use command set-variable directly in stage actions
(each test runs in an isolated Emacs session, so do not use
make-local-variable unless testing buffer-local isolation across two buffers):
reply to its first minibuffer prompt with the variable name and RET, then its
second prompt with the value in Lisp syntax (quoting strings in double quotes)
and RET. Keep variable changes in the same goal as the edit that makes their
effect visible rather than in a separate work-only goal. Interactive commands like set-fill-column prompt for their
value in the minibuffer when called without a prefix argument. Note that Emacs
auto-fill-mode breaks a line only when a space or newline is typed past
fill-column, so end sample paragraphs with a trailing space when testing line
wrapping.

Use one work goal for each original assertion phase, plus necessary setup.
When the original checks only final results, keep its work in one goal and put
those assertions after all its requested edits. Do not attach a final assertion
to an earlier partial goal. All planned actions remain available as alternatives
throughout the interaction, and completion history can establish earlier work.
Navigation and prompt replies belong to their outcome goal, not separate guessed
milestones. Changing editing targets does not itself need a new goal.
Type only requested
hard newlines and indentation. M-< moves to beginning-of-buffer, M-> to the end;
C-n/C-p move one line. RET confirms, TAB completes, C-g cancels. Keys may be
remapped by the active UI. Check selected-window focus and actual cursor target
before editing. A visible interface in another window is not selected.

The decision model receives original instructions, actual action events, current
frames and recorded observations. It can request new literal input or action
choices from tool-free chat. It must judge only original assertions after their
requested operations happened. A deliberately false assertion stays false;
never modify the task to make it pass. Limit the plan to 12 goals and 60 actions."
  "Planning guidance for adaptive routes with immutable original assertions.")

(defun llm-test--spec-source-lines (setup test)
  "Return stable source IDs paired with nonempty lines of SETUP and TEST."
  (cl-loop for (prefix . text) in (list (cons "setup" setup) (cons "test" test))
           append (cl-loop for line in (split-string text "\n") for i from 1
                           unless (string-empty-p (string-trim line))
                           collect (cons (format "%s-%d" prefix i)
                                         (string-trim line)))))

(defun llm-test--prerequisite-source-error (requirement setup test &optional native-help)
  "Return a source-attribution defect for REQUIREMENT in SETUP and TEST.
NATIVE-HELP can establish exact names of native UI buffers."
  (let* ((kind (car requirement)) (value (cadr requirement))
         (ids (nth 2 requirement))
         (lines (llm-test--spec-source-lines setup test))
         (source (and (listp ids)
                      (mapconcat (lambda (id) (or (cdr (assoc id lines)) ""))
                                 ids " ")))
         (names (pcase value
                  ("RET" '("RET" "Return" "Enter" "C-m"))
                  ("TAB" '("TAB" "Tab" "C-i"))
                  ("SPC" '("SPC" "Space"))
                  ("ESC" '("ESC" "Escape"))
                  ("DEL" '("DEL" "Backspace"))
                  (_ (list value))))
         (case-fold-search nil))
    (cond
     ((or (not ids) (not (listp ids)) (> (length ids) 12)
          (seq-some (lambda (id) (not (assoc id lines))) ids))
      (format "Prerequisite %S needs valid source line IDs from the original specification"
              requirement))
     ((and (eq kind 'selected-buffer)
           (not (string-match-p (regexp-quote value) (concat setup "\n" test)))
           (not (and native-help
                     (string-match-p (regexp-quote value) native-help))))
      (format "Exact buffer prerequisite %S has no known identity in the original specification or native help. Use selected-buffer-prefix/suffix for a named pattern or observed evidence; never a runtime placeholder."
              requirement))
     ((and (memq kind '(selected-buffer-prefix selected-buffer-suffix))
           (not (string-match-p (regexp-quote value) source)))
      (format "Buffer pattern prerequisite %S must cite its literal prefix/suffix" requirement))
     ((and (eq kind 'key)
           (not (seq-some
                 (lambda (name)
                   (string-match-p
                    (concat "\\(?:\\`\\|[^[:alnum:]-]\\)"
                            (regexp-quote name)
                            "\\(?:\\'\\|[^[:alnum:]-]\\)") source)) names)))
      (format "Prerequisite %S is a chosen route, not an identifier named in its source. Use observed evidence of the requested work and keep routes optional."
              requirement)))))

(defun llm-test--mandatory-operation-p (requirement setup test)
  "Whether REQUIREMENT names a command/key explicitly in its original source.
Generated input channels and intermediate states are always advisory."
  (and (memq (car requirement) '(command key))
       (not (llm-test--prerequisite-source-error requirement setup test))
       (let* ((lines (llm-test--spec-source-lines setup test))
              (source (mapconcat
                       (lambda (id) (or (cdr (assoc id lines)) ""))
                       (nth 2 requirement) " "))
              (case-fold-search nil))
         (string-match-p
          (concat "\\(?:\\`\\|[^[:alnum:]-]\\)"
                  (regexp-quote (cadr requirement))
                  "\\(?:\\'\\|[^[:alnum:]-]\\)") source))))

(defun llm-test--operation-before-check-p (requirement check)
  "Whether REQUIREMENT precedes CHECK in the original specification.
Source-associated transient assertions do not wait for later named operations."
  (let* ((test-lines (seq-filter (lambda (id) (string-prefix-p "test-" id))
                                 (nth 5 check)))
         (limit (and test-lines
                     (apply #'max (mapcar
                                   (lambda (id) (string-to-number (substring id 5)))
                                   test-lines)))))
    (or (not limit)
        (seq-every-p
         (lambda (id) (or (string-prefix-p "setup-" id)
                         (<= (string-to-number (substring id 5)) limit)))
         (nth 2 requirement)))))

(defun llm-test--original-work-scope (setup test check)
  "Return original work text through the source-associated CHECK.
Later operations cannot prevent judging an earlier requested observation."
  (let* ((ids (seq-filter (lambda (id) (string-prefix-p "test-" id))
                          (nth 5 check)))
         (limit (and ids (apply #'max
                                (mapcar (lambda (id)
                                          (string-to-number (substring id 5))) ids)))))
    (concat "Original setup:\n" setup "\nOriginal test through this assertion:\n"
            (if limit
                (mapconcat #'identity (seq-take (split-string test "\n") limit) "\n")
              test))))

(defun llm-test--plan-decision-actions
    (provider setup test &optional emacs-info original-test)
  "Ask PROVIDER once for actions covering SETUP and TEST.
EMACS-INFO supplies native command help and validation inventories.
ORIGINAL-TEST excludes repair feedback when validating source quotations."
  (unless (memq 'json-response (llm-capabilities provider))
    (error "Planner provider does not advertise JSON schema support"))
  (let* ((llm-warn-on-nonfree nil)
         (reference (llm-test--planning-reference emacs-info setup test))
         (sources (llm-test--spec-source-lines setup (or original-test test)))
         (schema (copy-tree llm-test--action-plan-response-schema t))
         (_free-schema
          (when llm-test-free-decision-actions
            (let* ((stage (plist-get (plist-get
                                      (plist-get schema :properties) :stages)
                                     :items))
                   (action (plist-get (plist-get
                                       (plist-get stage :properties) :actions)
                                      :items))
                   (kind (plist-get (plist-get action :properties) :kind)))
              (setf (plist-get kind :enum)
                    ["command" "key" "input" "request-input" "wait"])
              (setf (plist-get (plist-get stage :properties) :requirements)
                    '(:type "array" :maxItems 12
                            :items
                            (:type "object"
                                   :properties
                                   (:kind (:type "string"
                                                 :enum ["selected-buffer" "selected-buffer-prefix"
                                                        "selected-buffer-suffix" "mode-enabled" "command"
                                                        "key" "buffer-input" "minibuffer-input"
                                                        "observed"])
                                          :value (:type "string")
                                          :source
                                          (:type "array" :minItems 1 :maxItems 12
                                                 :items (:type "string" :enum nil)))
                                   :required ["kind" "value" "source"]
                                   :additionalProperties :false)))
              (setf (plist-get
                     (plist-get
                      (plist-get
                       (plist-get
                        (plist-get (plist-get stage :properties) :requirements)
                        :items) :properties) :source) :items)
                    (list :type "string" :enum (vconcat (mapcar #'car sources))))
              (setf (plist-get (plist-get stage :properties) :checks)
                    (list :type "array" :minItems 0 :maxItems 12
                          :items
                          (list :type "object" :properties
                                (list :text '(:type "string")
                                      :role '(:type "string" :enum ["assertion" "progress"])
                                      :source
                                      (list :type "array" :minItems 1 :maxItems 12
                                            :items
                                            (list :type "string" :enum
                                                  (vconcat (mapcar #'car sources)))))
                                :required ["text" "source" "role"]
                                :additionalProperties :false)))
              (setf (plist-get stage :required)
                    ["goal" "actions" "checks" "requirements"]))))
         (prompt
          (llm-make-chat-prompt
           (format "Setup:\n%s\n\nTest:\n%s%s\n\nNative mode commands and documentation:\n%s"
                   setup test
                   (if llm-test-free-decision-actions
                       (concat
                        "\n\nOriginal source line IDs (use these for prerequisites):\n"
                        (mapconcat
                         (lambda (entry)
                           (format "%s: %s" (car entry) (cdr entry)))
                         sources "\n"))
                     "")
                   (plist-get reference :docs))
           :context
           (concat
            "Plan this Emacs test as ordered milestones. Return JSON with "
            "instructions and stages. Each stage has goal, actions, and checks. "
            "The actions are an ORDERED sequence of user operations to execute "
            "ONCE. The checks are assertions about the observed state AFTER "
            "that sequence completes. Checks never execute commands or confirm "
            "prompts. Include every setup action and every expected result. "
            "Preserve explicit then/before/after order in setup and test. "
            "Enabling a feature earlier can remap commands that must run first. "
            "Check intermediate results before dismissing their UI, in the "
            "stage where they are visible. "
            "Copy the original expected assertions verbatim where possible. "
            "Keep each check to one observable fact. Do not invent computed "
            "length, column, or arithmetic assertions absent from the test. "
            "Checks must express the original assertions or the observable state "
            "needed for the next operation. Add no highlight, decoration, or "
            "exact prompt-wording assertions unless the test requires them. "
            "Check a prompt's purpose and input context, not invented wording. "
            "Each action has kind, value, description, optional (boolean), and "
            "context (buffer, minibuffer, or key-prompt). Context identifies "
            "where that action is meaningful. Every prompt reply and its "
            "confirmation are optional=true, even when you expect a prompt: "
            "they execute only if that prompt actually appears. Use the input "
            "format and delimiters from native help; spaces in completion "
            "minibuffers can trigger completion rather than insert a separator. "
            "Do not assume multiple values can be separated by spaces. Minibuffer "
            "input and RET confirmations use context=minibuffer. Single-key "
            "answers use context=key-prompt. Never answer a nonexistent prompt. "
            "Commands and buffer input use context=buffer. Positioning actions "
            "are optional=true with context=buffer and descriptions naming "
            "the exact destination: skip them only when point is already there. "
            "Required edits and explicitly requested key actions are optional=false. "
            "Kinds: command (interactive name, no arguments), buffer-input "
            "(literal text), minibuffer-input (literal input, no RET), key "
            "(Emacs kbd notation). Only these four kinds execute operations. "
            "A new buffer requires ALL THREE operations: command switch-to-buffer, "
            "minibuffer-input with the name, and key RET. A check cannot replace "
            "RET. Example stage: {\"goal\":\"Select work buffer\","
            "\"actions\":[{\"kind\":\"command\",\"value\":\"switch-to-buffer\","
            "\"description\":\"Open buffer prompt\",\"optional\":false,\"context\":\"buffer\"},"
            "{\"kind\":\"minibuffer-input\",\"value\":\"work\","
            "\"description\":\"Type buffer name\",\"optional\":true,\"context\":\"minibuffer\"},"
            "{\"kind\":\"key\",\"value\":\"RET\",\"description\":\"Accept name\","
            "\"optional\":true,\"context\":\"minibuffer\"}],\"checks\":[\"Selected buffer is work and the minibuffer is closed\"]}. "
            "Use at most 12 stages and 60 operations. Keep stages small. "
            "Typing leaves point at the END of input. Navigate from known "
            "anchors: M-< puts point on line ONE, M-> at the end, C-n one line down, C-p "
            "one line up. From M-<, line N takes N-1 C-n actions. Prefer goto-line "
            "with a numeric minibuffer reply for a known logical line number. "
            "The frame reports point-line, point-column, and visible text at "
            "point; verify the editing target before a context-sensitive edit. "
            "Never invent prefix arguments for navigation. Use "
            "real command names and bound keys. Every key action "
            "must be ONE native binding. Use several ordered actions for multiple "
            "navigation keys. Before context-sensitive editing, navigate to a "
            "known target line using a buffer anchor; do not assume structural "
            "editing preserves point or creates no ending newline. Split at transitions into/out of "
            "prompts. Do not invent input for commands that act immediately. "
            "If a command might prompt, mark conditional responses optional "
            "and describe the condition. Required edits are optional=false. "
            "Toggle a mode only once. Literal input must include exactly the "
            "requested newlines; add no trailing newline unless needed. "
            "Indentation used to present a text block in the specification is "
            "not literal input unless explicitly requested; preserve the "
            "target mode's syntax and explicitly required indentation. Never "
            "generate Elisp or eval commands. Inspect the frame, not internals. "
            "Lines ending with newline characters are hard breaks; visual wraps "
            "have no newline. A requested false assertion must remain false: "
            "perform the requested operations and then check that assertion. "
            "Never alter the task or text to make a check pass. Use the native "
            "command reference to choose real commands and their actual "
            "effects. M-x is a key sequence, not a command name. Use the exact "
            "key sequence requested by the test: a rebound key can invoke a "
            "different command than its usual global binding. Keep assertions "
            "faithful to the original test even when that makes them fail. "
            "The frame includes key-bindings for planned keys. Verify mode "
            "effects through that routing or the resulting UI; do not add "
            "unobservable variable checks. Do not add exploratory operations "
            "merely to verify visible text. The frame supplies visible-start/end "
            "and point-min/max: matching bounds mean the accessible buffer is "
            "fully visible. Lines include hard newline characters but no "
            "newline for visual wraps. Use that evidence directly in checks; "
            "do not navigate to prove facts already visible in the frame. "
            "Commands may ask for single-key answers in the echo area without "
            "opening a minibuffer. The frame's input-request describes these "
            "prompts. Do not require an active minibuffer for a single-key "
            "confirmation; plan a key response."
            (when llm-test-free-decision-actions
              (concat
               " This run supports free decision exploration and runtime "
               "observation waits: kind=wait, value=\"3\", context=buffer. "
               "Offer a wait only in goals that involve a real asynchronous "
               "operation, never to repair text or as final verification. "
               "catalog expansion. Stages are ordered goals; their operations "
               "and progress checkpoints are advisory. Each check has role "
               "assertion ONLY for an observation or expected result actually "
               "requested by the original test; role progress for an inferred "
               "preparation fact (typed input, an intermediate prompt, cursor "
               "position or mode) that the original never asks to verify. "
               "Never turn an inferred intermediate state into an original "
               "assertion. Preserve every original assertion exactly, including "
               "deliberately false assertions. Progress checkpoints do not "
               "pass, fail or block original assertions. Operations "
               "are useful suggestions, not mandatory scripts. For values "
               "known only after a UI opens, use kind=request-input with "
               "value describing the needed visible value and its input context. "
               "This declares a missing runtime input; it does not execute "
               "typing. Never emit empty or invented placeholder text. "
               "The decision agent can request "
               "additional actions and literal text from chat after observing "
               "the UI. Include the requested observable assertions and "
               "useful initial operations, even when the route is uncertain.")))
           :response-format schema
           :temperature 0))
         (_free-context
          (when llm-test-free-decision-actions
            (setf (llm-chat-prompt-context prompt)
                  llm-test--free-planning-instructions)))
         (response nil) (failure nil) (finished nil)
         (request
          (llm-chat-async
           provider prompt
           (lambda (value) (setq response value finished t))
           (lambda (type message)
             (setq failure (format "%s: %s" type message)
                   finished t)))))
    (let ((deadline (+ (float-time) 45)))
      (while (and (not finished) (< (float-time) deadline))
        (sit-for 0.1)))
    (unless finished
      (llm-cancel-request request)
      (error "Action planning timed out after 45 seconds"))
    (when failure (error "Action planning failed: %s" failure))
    (unless (stringp response)
      (error "Action planning returned no text"))
    (llm-test--log "[Planner response] %s" response)
    (let ((plan (llm-test--parse-action-plan response setup)))
      (when (and llm-test-free-decision-actions
                 (or (not (plist-get plan :stages))
                     (seq-some (lambda (stage)
                                 (not (plist-member stage :requirements)))
                               (plist-get plan :stages))))
        (error "Free plan requires explicit prerequisite lists"))
      ;; Free routes are proposals; reject invalid candidates, not faithful goals.
      (when reference
        (let (rejected)
          (dolist (action
                   (if (plist-get plan :stages)
                       (cl-loop for stage in (plist-get plan :stages)
                                append (plist-get stage :actions))
                     (plist-get plan :actions)))
            (let ((invalid
                   (pcase (car action)
                     ('key
                      (not (or (member (cadr action) (plist-get reference :keys))
                               (and (equal (nth 4 action) "key-prompt")
                                    (= (length (kbd (cadr action))) 1)))))
                     ('command
                      (not (member (symbol-name (cadr action))
                                   (plist-get reference :commands)))))))
              (when invalid
                (if llm-test-free-decision-actions
                    (progn
                      (push action rejected)
                      (llm-test--log "[Rejected initial route] %S" action))
                  (error "Planned %s is absent from native bindings: %s"
                         (car action) (cadr action))))))
          (dolist (stage (plist-get plan :stages))
            (setf (plist-get stage :actions)
                  (seq-remove (lambda (action) (memq action rejected))
                              (plist-get stage :actions))))))
      (when llm-test-free-decision-actions
        (dolist (stage (plist-get plan :stages))
          (dolist (action (plist-get stage :actions))
            (when (and (memq (car action) '(verify progress)) (nth 5 action)
                       (seq-some (lambda (id) (not (assoc id sources)))
                                 (nth 5 action)))
              (error "Assertion cites an unknown original source line")))
          (dolist (requirement (plist-get stage :requirements))
            (when-let* ((problem (llm-test--prerequisite-source-error
                                 requirement setup (or original-test test)
                                 (plist-get reference :docs))))
              (llm-test--log "[Advisory source warning] %s" problem))
            (pcase (car requirement)
              ((or 'command 'mode-enabled)
               (unless (or (not reference)
                           (member (cadr requirement) (plist-get reference :commands)))
                 (error "Prerequisite %s is absent from native command names: %s"
                        (car requirement) (cadr requirement))))
              ('key
               (unless (or (not reference)
                           (member (cadr requirement) (plist-get reference :keys)))
                 (error "Prerequisite key is absent from native bindings: %s"
                        (cadr requirement))))))))
      (let ((actions (if (plist-get plan :stages)
                         (cl-loop for stage in (plist-get plan :stages)
                                  append (plist-get stage :actions))
                       (plist-get plan :actions))))
        (dolist (mode (llm-test--decision-named-commands setup))
          (unless (or (and llm-test-free-decision-actions
                           (seq-some
                            (lambda (stage)
                              (seq-some
                               (lambda (requirement)
                                 (and (memq (car requirement) '(command mode-enabled))
                                      (equal (cadr requirement) (symbol-name mode))))
                               (plist-get stage :requirements)))
                            (plist-get plan :stages)))
                      (seq-some
                   (lambda (action)
                     (and (memq (car action) '(command minibuffer-input verify))
                          (string-match-p
                           (regexp-opt (list (symbol-name mode)) 'symbols)
                           (format "%s" (cadr action))))) actions))
            (error (if llm-test-free-decision-actions
                       "Plan omits setup mode %s; include its command action in setup (keeping checks=[] for setup-only stages)"
                     "Plan omits setup mode %s; include its requested operation and an observable check")
                   mode))))
      (llm-test--log "[Plan instructions] %s" (plist-get plan :instructions))
      (llm-test--log "[Action plan] %S" plan)
      (when reference
        (setf (plist-get plan :native-help) (plist-get reference :docs)))
      plan)))

(defun llm-test--decision-act (emacs-info action)
  "Execute ACTION in EMACS-INFO and return its result."
  (pcase (car action)
    ('wait
     ;; Process parent callbacks while the UI subprocess runs independently.
     (unless (equal (cadr action) 3) (error "Invalid observation wait"))
     (sit-for 3)
     "Waited 3 seconds; observe the UI again")
    ('focus-window
     (unless (and (integerp (cadr action)) (>= (cadr action) 0)
                  (stringp (nth 5 action)))
       (error "Invalid visible window target"))
     (llm-test--eval-in-emacs
      emacs-info
      (format
       "(let ((window (nth %d (window-list nil 'no-minibuf))))
          (unless (and (window-live-p window)
                       (equal (buffer-name (window-buffer window)) %S))
            (error \"Visible window target changed; observe again\"))
          (select-window window)
          (buffer-name (window-buffer window)))"
       (cadr action) (nth 5 action))))
    ('key
     (llm-test--eval-in-emacs
      emacs-info
      (format "(progn (setq unread-command-events
                            (append unread-command-events
                                    (listify-key-sequence (kbd %S))))
                      \"Keys queued\")"
              (cadr action))))
    ('text
     (llm-test--eval-in-emacs
      emacs-info
      (format "(with-current-buffer (window-buffer (selected-window))
                 (atomic-change-group (execute-kbd-macro %S))
                 \"Text typed\")"
              (cadr action))))
    ('command
     (llm-test--eval-in-emacs
      emacs-info
      (format "(progn (run-at-time 0 nil (lambda ()
                        (with-current-buffer (window-buffer (selected-window))
                          (call-interactively '%s))))
                      \"Command scheduled\")"
              (cadr action))))
    ((or 'buffer-input 'minibuffer-input)
     (llm-test--eval-in-emacs
      emacs-info
      (format "(if (eq (and (active-minibuffer-window) t) %S)
                   (progn %s \"Text entered\")
                 (error \"Wrong input context\"))"
              (eq (car action) 'minibuffer-input)
              (format (if (eq (car action) 'minibuffer-input)
                          "(llm-test--paste-minibuffer-text %S)"
                        "(execute-kbd-macro %S)") (cadr action)))))))

(defun llm-test--decision-complete-mode-setup
    (emacs-info setup commands)
  "Apply mode COMMANDS to SETUP's buffer in EMACS-INFO."
  (let* ((state (read (llm-test--eval-in-emacs
                       emacs-info llm-test--frame-state-elisp)))
         (frame (json-parse-string state :object-type 'alist
                                   :array-type 'list
                                   :null-object nil :false-object nil))
         (selected (alist-get "selected-window" frame nil nil #'string=))
         (buffer (alist-get "buffer" selected nil nil #'string=))
         (minibuffer (alist-get "minibuffer" frame nil nil #'string=))
         (target (car (llm-test--decision-literals setup))))
    (when (and (not (alist-get "active" minibuffer nil nil #'string=))
               (or (null target) (equal buffer target)))
      (dolist (command
               (llm-test--decision-pending-setup commands nil state))
        (llm-test--log "[Decision setup] Run %s in %s" command buffer)
        (llm-test--decision-act emacs-info (list 'command command))
        (sit-for 0.1)))))

(defun llm-test--run-legacy-decision-test (provider emacs-info setup test
                                           &optional plan)
  "Try SETUP and TEST using PROVIDER in EMACS-INFO.
Return a test result on a confident verdict, or nil to use chat."
  (let ((instructions (format "Setup instructions:\n%s\n\nTest to execute:\n%s"
                              setup test))
        (llm-warn-on-nonfree nil)
        (required-commands (llm-test--decision-named-commands setup))
        (history nil) (observations nil)
        (last-state nil) (stalls 0) (result nil)
        (step 0) (continue t))
    (while (and continue (< step llm-test-decision-max-actions))
      (cl-incf step)
      (let* ((state (read (llm-test--eval-in-emacs
                          emacs-info llm-test--frame-state-elisp)))
             (actions (seq-take
                       (llm-test--decision-actions emacs-info instructions
                                                   plan)
                       252))
             (choices nil)
             (number 0))
        (llm-test--log "[Decision frame %d]\n%s" step state)
        (when (equal state last-state)
          (cl-incf stalls))
        (setq last-state state)
        (when (>= stalls 3)
          (setq continue nil))
        (when continue
          (dolist (action actions)
            (push (cons (intern (format "a%d" number)) (nth 2 action))
                  choices)
            (cl-incf number))
          (setq choices (nreverse choices))
          (setq choices
                (append choices
                        '((pass . "Test objective is verified in the observed state")
                          (fail . "Observed state contradicts the test objective")
                          (handoff . "No offered action or literal can advance the test; unlisted text or Elisp is required"))))
          (let* ((question
                  (make-llm-question-choice
                   :name 'action
                   :instructions
                   "Choose one action that advances the setup and test.  Select pass only when the expected result is directly verified in the observed state.  Select handoff if the needed input is absent from the choices."
                   :choices choices))
                 (answer (alist-get 'action
                                    (llm-decide
                                     provider (list question)
                                     (format "Instructions:\n%s\n\nCurrent frame:\n%s\n\nSetup commands still needed:\n%s\n\nRecent actions:\n%s"
                                             instructions state
                                             (mapconcat
                                              #'symbol-name
                                              (llm-test--decision-pending-setup
                                               required-commands history state)
                                              ", ")
                                             (mapconcat #'identity
                                                        (reverse history) "\n")))))
                 (choice (and (llm-decision-choice-p answer)
                              (llm-decision-choice-choice answer)))
                 (confidence (and (llm-decision-choice-p answer)
                                  (llm-decision-choice-confidence answer))))
            (llm-test--log "[Decision %d] %s (%.2f)" step choice
                           (or confidence 0.0))
            (cond
             ((or (not confidence) (eq choice 'handoff))
              (setq continue nil))
             ((memq choice '(pass fail))
              (let ((pending
                     (llm-test--decision-pending-setup
                      required-commands history state)))
                (if pending
                    (progn
                      (push (format "Complete setup commands: %s"
                                    (mapconcat #'symbol-name pending ", "))
                            history)
                      (dolist (command pending)
                        (when (string-prefix-p
                               "Major mode"
                               (or (documentation command t) ""))
                          (llm-test--log "[Decision setup] Run %s" command)
                          (llm-test--decision-act
                           emacs-info (list 'command command))
                          (sit-for 0.1))))
                  (let* ((verification
                          (alist-get
                           'passed
                           (llm-decide
                            provider
                            (list
                             (make-llm-question-bool
                              :name 'passed
                              :instructions
                              "Has the test actually passed, based on the observed state and actions?"
                              :true-description
                              "The setup and test actions were completed and the expected outcome is visible."
                              :false-description
                              "An action is missing, the outcome is not visible, or the result differs from the expectation."))
                            (format "Instructions:\n%s\n\nObserved frame:\n%s\n\nObserved action trajectory:\n%s"
                                    instructions state
                                    (mapconcat #'identity
                                               (reverse
                                                (seq-take observations 10))
                                               "\n")))))
                         (probability
                          (and (llm-decision-bool-p verification)
                               (llm-decision-bool-confidence
                                verification))))
                    (llm-test--log "[Decision verification] %.2f"
                                   (or probability 0.0))
                    (when (and probability
                               (or (and (eq choice 'pass)
                                        (>= probability 0.8))
                                   (and (eq choice 'fail)
                                        (<= probability 0.2))))
                      (setq result
                            (make-llm-test-result
                             :passed-p (eq choice 'pass)
                             :reason (format
                                      "Decision verification %.2f: %s"
                                      probability state))))
                    (setq continue nil)))))
             ((< confidence llm-test-decision-min-confidence)
              (setq continue nil))
             (t
              (let* ((index (and (symbolp choice)
                                 (string-match "\\`a\\([0-9]+\\)\\'"
                                               (symbol-name choice))
                                 (string-to-number (match-string 1
                                                                  (symbol-name choice)))))
                     (action (and index (nth index actions))))
                (if (not action)
                    (setq continue nil)
                  (push (nth 2 action) history)
                  (llm-test--log "[Decision action] %S" action)
                  (llm-test--decision-act emacs-info action)
                  (sit-for 0.1)
                  (llm-test--decision-complete-mode-setup
                   emacs-info setup required-commands)
                  (let ((next-state
                         (read (llm-test--eval-in-emacs
                                emacs-info llm-test--frame-state-elisp))))
                    (llm-test--log "[Decision frame after action %d]\n%s"
                                   step next-state)
                    (push (format "%s -> %s" (nth 2 action) next-state)
                          observations))))))))))
    result))

(defun llm-test--run-catalog-decision-test (provider emacs-info setup test &optional plan)
  "Execute PLAN through PROVIDER in EMACS-INFO for SETUP and TEST."
  (if (not plan)
      (llm-test--run-legacy-decision-test provider emacs-info setup test)
    (let* ((actions (plist-get plan :actions))
           (required (seq-filter (lambda (a) (eq (car a) 'verify)) actions))
           (verified nil) (rejected nil) (history nil)
           (result nil) (running t) (step 0))
      (while (and running (< step llm-test-decision-max-actions))
        (cl-incf step)
        (let* ((state (read (llm-test--eval-in-emacs
                             emacs-info llm-test--frame-state-elisp)))
               (frame (condition-case nil
                          (json-parse-string state :object-type 'alist
                                             :false-object nil :null-object nil)
                        (error nil)))
               (minibuffer-active
                (alist-get 'active (alist-get 'minibuffer frame)))
               (available
                (seq-remove
                 (lambda (a)
                   (or (member a verified)
                       (equal state (cdr (assoc a rejected)))
                       (pcase (car a)
                         ('minibuffer-input (not minibuffer-active))
                         ((or 'buffer-input 'command 'verify)
                          minibuffer-active))))
                 actions))
               (choices (cl-loop for a in available for i from 0
                                 collect (cons (intern (format "a%d" i))
                                               (format "%s/%s: %s" (car a)
                                                       (cadr a) (nth 2 a)))))
               (context (format "YAML setup:\n%s\nTest:\n%s\nPlan:\n%s\nCurrent frame:\n%s\nFull action and judgment history:\n%s"
                                setup test (plist-get plan :instructions) state
                                (mapconcat #'identity (reverse history) "\n")))
               (answer (alist-get
                        'action
                        (and choices
                             (llm-decide
                              provider
                              (list (make-llm-question-choice
                                     :name 'action :choices choices
                                     :instructions "Choose the next action from the plan. Use the history to avoid repeating completed input or toggling enabled modes. Verify only after all setup and typing are complete. Fail only for an observed contradiction, not an unfinished step."))
                              context))))
               (choice (and (llm-decision-choice-p answer)
                            (llm-decision-choice-choice answer)))
               (confidence (and (llm-decision-choice-p answer)
                                (llm-decision-choice-confidence answer)))
               (index (cl-position choice choices :key #'car))
               (action (and index (nth index available))))
          (llm-test--log "[Decision frame %d]\n%s" step state)
          (llm-test--log "[Decision history] %S" (reverse history))
          (llm-test--log "[Decision choices] %S" choices)
          (llm-test--log "[Decision %d] %s (%s)" step choice confidence)
          (cond
           ((or (null action) (null confidence)
                (< confidence llm-test-decision-min-confidence))
            (setq running nil))
           ((memq (car action) '(fail judge))
            (push (format "FAIL: %S" action) history)
            (setq result (make-llm-test-result :passed-p nil
                                               :reason (cadr action))
                  running nil))
           ((eq (car action) 'verify)
            (let* ((judgment
                    (alist-get
                     'verified
                     (llm-decide
                      provider
                      (list (make-llm-question-bool
                             :name 'verified
                             :instructions (format "Is this assertion supported by the observed state after completing the required setup and input? %s" (cadr action))
                             :true-description "The assertion is visibly satisfied and required actions are complete."
                             :false-description "The assertion is false, unobserved, or premature."))
                      context)))
                   (probability (and (llm-decision-bool-p judgment)
                                     (llm-decision-bool-confidence judgment))))
              (push (format "Verify %S: probability %s" (cadr action)
                            probability) history)
              (llm-test--log "[Verification] %s" (car history))
              (if (and probability (>= probability 0.8))
                  (progn
                    (push action verified)
                    (when (= (length verified) (length required))
                      (setq result (make-llm-test-result
                                    :passed-p t :reason
                                    (mapconcat #'identity (reverse history) "\n"))
                            running nil)))
                (setf (alist-get action rejected nil nil #'equal) state))))
           (t
            (llm-test--log "[Decision action] %S" action)
            (let ((outcome
                   (condition-case err
                       (llm-test--decision-act emacs-info action)
                     (error
                      (setq running nil)
                      (llm-test--log "[Decision action error] %s"
                                     (error-message-string err))
                      (format "Execution error: %s"
                              (error-message-string err))))))
              (sit-for 0.1)
              (let ((after (read (llm-test--eval-in-emacs
                                  emacs-info llm-test--frame-state-elisp))))
                (push (format "Action %S => %s\nFrame after: %s"
                              action outcome after) history)
                (llm-test--log "[Decision frame after action %d]\n%s"
                               step after)))))))
      result)))

(defun llm-test--parse-stage-plan (object)
  "Validate a milestone plan OBJECT, preserving repeated action occurrences."
  (let ((instructions (alist-get "instructions" object nil nil #'string=))
        (stages (alist-get "stages" object nil nil #'string=))
        (total 0) parsed)
    (unless (and (stringp instructions) (< 0 (length instructions) 8001)
                 (listp stages) (< 0 (length stages) 13))
      (error "Plan requires instructions and 1 to 12 stages"))
    (dolist (stage stages)
      (let* ((goal (alist-get "goal" stage nil nil #'string=))
             (items (alist-get "actions" stage nil nil #'string=))
             (checks (alist-get "checks" stage nil nil #'string=))
             (items
              (append items
                      (mapcar (lambda (check)
                                (let ((text (if (stringp check) check
                                              (alist-get "text" check nil nil #'string=)))
                                      (source (and (listp check)
                                                   (alist-get "source" check nil nil #'string=)))
                                      (role (and (listp check)
                                                 (alist-get "role" check nil nil #'string=))))
                                  (unless (member role '(nil "assertion" "progress"))
                                    (error "Invalid check role"))
                                  (unless (and (stringp text) (< 0 (length text) 1001)
                                               (or (stringp check)
                                                   (and (listp source) source
                                                        (seq-every-p #'stringp source))))
                                    (error "Invalid milestone check"))
                                  `((kind . ,(if (equal role "progress") "progress" "verify"))
                                    (value . ,text)
                                    (description . "Milestone assertion")
                                    (optional . nil) (check-source . ,source)))) checks)))
             ;; The required goal is itself a milestone postcondition.
             (items (if (or (assoc "requirements" stage #'string=)
                            (seq-some
                             (lambda (item)
                               (equal (alist-get "kind" item nil nil #'string=)
                                      "verify")) items))
                        items
                      (append items
                              (list `((kind . "verify") (value . ,goal)
                                      (description . "Milestone postcondition")
                                      (optional . nil))))))
             (catalog (llm-test--parse-action-plan
                       (json-encode
                        `(:instructions ,instructions :actions ,(vconcat items)))
                       nil t (assoc "requirements" stage #'string=)))
             (actions (plist-get catalog :actions)))
        (unless (and (stringp goal) (< 0 (length goal) 1001))
          (error "Stage requires an observable goal"))
        (cl-incf total (length actions))
        (when (> total 60) (error "Plan exceeds 60 actions"))
        (setq actions
              (cl-mapcar
               (lambda (action item)
                 (let ((optional (alist-get "optional" item nil nil #'string=))
                       (context (alist-get "context" item nil nil #'string=)))
                   (unless (memq optional '(nil t))
                     (error "Action optional must be a boolean"))
                   (unless (member context '(nil "buffer" "minibuffer" "key-prompt"))
                     (error "Invalid action context: %S" context))
                   (append action (list optional context)
                           (when (alist-get "check-source" item nil nil #'string=)
                             (list (alist-get "check-source" item nil nil #'string=))))))
               actions items))
        (let ((requirements (assoc "requirements" stage #'string=)))
          (when requirements
            (unless (and (listp (cdr requirements))
                         (<= (length (cdr requirements)) 12))
              (error "Stage requirements must be a list of at most 12 items"))
            (setq requirements
                  (mapcar
                   (lambda (item)
                     (let ((kind (alist-get "kind" item nil nil #'string=))
                           (value (alist-get "value" item nil nil #'string=))
                           (source (alist-get "source" item nil nil #'string=)))
                       (unless (and (member kind
                                            '("selected-buffer" "selected-buffer-prefix"
                                              "selected-buffer-suffix" "mode-enabled"
                                              "command" "key" "buffer-input"
                                              "minibuffer-input" "observed"))
                                    (stringp value) (< 0 (length value) 20001))
                         (error "Invalid prerequisite contract"))
                       (when (and (member kind '("command" "mode-enabled"))
                                  (not (llm-test--user-command-p value)))
                         (error "Prerequisite %s requires a native symbol name, not a display label: %s"
                                kind value))
                       (append
                        (list (intern kind)
                              (if (equal kind "key")
                                  (llm-test--canonical-key value) value))
                        (when source
                          (unless (and (listp source) (< 0 (length source) 13)
                                       (seq-every-p #'stringp source))
                            (error "Invalid prerequisite source line IDs"))
                          (list source)))))
                   (cdr requirements)))
            (push (list :goal goal :actions actions
                        :requirements requirements) parsed))
          (unless (assoc "requirements" stage #'string=)
            (push (list :goal goal :actions actions) parsed)))))
    (unless (seq-some (lambda (stage)
                        (seq-some (lambda (action) (eq (car action) 'verify))
                                  (plist-get stage :actions))) parsed)
      (error "Plan must preserve at least one original assertion"))
    (list :instructions instructions :stages (nreverse parsed))))

(defvar llm-test--decision-history nil
  "Action and judgment history retained for chat handoff.")

(defconst llm-test--decision-observation-guide
  "The frame is the current observation. Window lines are visible display text. \
A newline character at the end of an entry is a hard buffer newline; entries \
without it indicate visual wrapping. Point is a character offset; point-line \
is the logical line number (starting at 1), point-column the column, and \
point-line-text the visible text at point. The active \
minibuffer reports its prompt, literal input, and rendered display (including \
inline completion candidates). Minibuffer point-index is the zero-based cursor \
offset within its input; input-length is the input size. Literal typing inserts \
at that cursor, not automatic replacement. C-a moves to the input beginning; \
C-k then clears its contents. C-g aborts the command and can invalidate runtime \
values, so do not use it merely to clear incorrect input. An input-request describes a \
single-key prompt, such as a confirmation, even without an active minibuffer. \
Its prompt is the echo-area text while the command waits for a key. \
Pending-display means an anonymous timed input poll or idle display computation; \
it is not a key question or proof that missing UI content is contradicted. While \
input-request is present, keys go directly to that reader; normal command-map \
bindings do not describe its answer keys, so key-bindings is empty. Older observations in the \
history do not describe the current frame. Verify only facts with evidence; \
absence of evidence is not an observed contradiction. The key-bindings field \
reports how the procedure's keys are routed in the current context, including \
mode remapping; this can show a mode's effect even without a minor-mode indicator. \
Compare visible-start/end with point-min/max to establish whether all accessible \
buffer text is visible. When the bounds match, all accessible text is on screen; \
when display-transformed is false, the lines then provide complete evidence \
about hard newlines and wrapping. When display-transformed is true, display \
properties or folding may hide characters; do not infer their underlying text. \
Highlights describe visible overlay faces and their text, including selections \
or transient matches."
  "General interpretation of decision observations.")

(defun llm-test--decision-frame (emacs-info)
  "Read a current frame from EMACS-INFO after bounded UI settling."
  (let* ((state (read (llm-test--eval-in-emacs
                       emacs-info llm-test--frame-state-elisp)))
         (frame (json-parse-string state :object-type 'alist
                                  :null-object nil))
         (pending (alist-get 'pending-display frame)))
    (when (and (numberp pending) (> pending 0))
      (llm-test--log "[Observation settling] Timed input poll: %.2fs" pending)
      (sit-for (min 0.5 (+ pending 0.05)))
      (setq state (read (llm-test--eval-in-emacs
                         emacs-info llm-test--frame-state-elisp))))
    state))

(defun llm-test--run-stage-decision-test
    (provider emacs-info setup test plan)
  "Execute PLAN through PROVIDER in EMACS-INFO for SETUP and TEST."
  (let ((stages (plist-get plan :stages))
        (stage-index 0) (action-index 0) (verified nil)
        (history nil) (result nil) (running t) (step 0)
        (last-transient nil)
        (print-escape-newlines t))
    (llm-test--eval-in-emacs
     emacs-info
     (format "(setq llm-test--observed-keys '%S
                    llm-test--observed-modes '%S)"
             (delete-dups
              (cl-loop for stage in stages
                       append (cl-loop for action in (plist-get stage :actions)
                                       when (eq (car action) 'key)
                                       collect (cadr action))))
             (delete-dups
              (append
               (llm-test--decision-named-commands (concat setup "\n" test))
               (cl-loop for stage in stages
                        append
                        (cl-loop for action in (plist-get stage :actions)
                                 for value = (cadr action)
                                 for name = (if (symbolp value)
                                                (symbol-name value) value)
                                 when (and (memq (car action)
                                                 '(command minibuffer-input))
                                           (string-suffix-p "-mode" name))
                                 collect (intern name)))))))
    (while (and running (< step llm-test-decision-max-actions))
      (cl-incf step)
      (let* ((state (llm-test--decision-frame emacs-info))
             (frame (json-parse-string state :object-type 'alist
                                       :false-object nil :null-object nil))
             (active (alist-get 'active (alist-get 'minibuffer frame)))
             (key-request (alist-get 'input-request frame))
             (stage (nth stage-index stages))
             (catalog (plist-get stage :actions))
             (operations (seq-filter
                          (lambda (a) (memq (car a)
                                            '(command key buffer-input
						      minibuffer-input))) catalog))
             (checks (seq-filter (lambda (a) (eq (car a) 'verify)) catalog))
             (next (nth action-index operations))
             (applicable
              (and next (pcase (car next)
                          ('minibuffer-input active)
                          ((or 'buffer-input 'command)
                           (not (or active key-request)))
                          ('key
                           (pcase (nth 4 next)
                             ("buffer" (not (or active key-request)))
                             ("minibuffer" active)
                             ("key-prompt" key-request)
                             (_ t)))
                          (_ t))))
             (_transient-observation
              (let ((current (list (alist-get 'minibuffer frame) key-request)))
                (when (and (not (equal current last-transient))
                           (or active key-request
                               (alist-get 'active (car last-transient))
                               (cadr last-transient)))
                  (push (format "Milestone %d, after operation %d: observed minibuffer %S; key prompt %S"
                                (1+ stage-index) action-index
                                (car current) key-request) history))
                (setq last-transient current)))
             (choices
              (if next
                  (append
                   (when applicable
                     (list (cons 'execute
                                 (format "Execute operation %d/%d: %s/%s: %s"
                                         (1+ action-index) (length operations)
                                         (car next) (cadr next) (nth 2 next)))))
                   (when (nth 3 next)
                     '((skip . "Skip this optional response because its prompt is absent, or this positioning action because point is already at its exact named destination")))
                   (unless (and (nth 3 next) (not applicable))
                     '((unobserved . "Handoff: the next planned action cannot progress this observed state"))))
                (append
                 (cl-loop for check in checks for i from 0
                          unless (memq i verified)
                          return
                          (list
                           (cons (intern (format "v%d" i))
                                 (format "Verify/%s: %s"
                                         (cadr check) (nth 2 check)))
                           (cons (intern (format "f%d" i))
                                 (format "Fail/Observed contradiction of: %s"
                                         (cadr check)))))
                 '((unobserved . "Handoff: required evidence is not visible; neither Verify nor Fail is justified")))))
             (context
              (format "%s\nSetup:\n%s\nTest:\n%s\nPlan instructions:\n%s\nPrevious action and judgment history (past observations):\n%s\nCURRENT milestone %d/%d: %s\nCompleted operations in this milestone: %d/%d\nOrdered operations in this milestone:\n%s\nCURRENT frame:\n%s"
                      llm-test--decision-observation-guide setup test
                      (plist-get plan :instructions)
                      (mapconcat #'identity (reverse history) "\n")
                      (1+ stage-index) (length stages) (plist-get stage :goal) action-index
                      (length operations)
                      (cl-loop for op in operations for i from 0
                               concat (format "%d [%s] %S\n" (1+ i)
                                              (cond ((< i action-index) "done")
                                                    ((= i action-index) "next")
                                                    (t "pending")) op))
                      state))
             (answer
              (alist-get
               'action
               (llm-decide
                provider
                (list (make-llm-question-choice
                       :name 'action :choices choices
                       :instructions
                       (if next
                           "Choose the next planned user action when applicable. For positioning, compare the named destination with point-line and point-line-text. Skip only an explicitly optional response whose prompt is absent or positioning already at its exact destination. Handoff if the planned action is inappropriate. This is a distinct operation occurrence: execute it even if the same command was used in an earlier occurrence. Use the remaining sequence to understand its purpose."
                         "Choose Verify for an assertion supported by the current frame and action history, Fail for an observed contradiction, or Handoff for unavailable evidence. Judge this milestone using its current frame and recorded observations. An intermediate assertion can be supported by the observation recorded before its UI was dismissed; do not require it to remain current.")))
                context)))
             (choice (and (llm-decision-choice-p answer)
                          (llm-decision-choice-choice answer)))
             (confidence (and (llm-decision-choice-p answer)
                              (llm-decision-choice-confidence answer))))
        (llm-test--log "[Decision context %d]\n%s" step context)
        (llm-test--log "[Decision choices] %S" choices)
        (llm-test--log "[Decision %d] %s (%s)" step choice confidence)
        (cond
         ((or (not (assq choice choices)) (not confidence)
              (< confidence llm-test-decision-min-confidence)
              (eq choice 'unobserved))
          (llm-test--log "[Decision handoff] %s (%s)" choice confidence)
          (setq running nil))
         ((eq choice 'skip)
          (push (format "Skipped optional action: %S" next) history)
          (cl-incf action-index))
         ((eq choice 'execute)
          (condition-case err
              (let ((outcome (llm-test--decision-act emacs-info next)))
                (llm-test--log "[Decision action] %S => %s" next outcome)
                (push (format "Action %S => %s" next outcome) history)
                (cl-incf action-index)
                (sit-for 0.1))
            (error
             (push (format "Execution error: %s" (error-message-string err))
                   history)
             (llm-test--log "[Decision handoff] %s" (car history))
             (setq running nil))))
         ((string-prefix-p "f" (symbol-name choice))
          (let ((check (nth (string-to-number
                             (substring (symbol-name choice) 1)) checks)))
            (push (format "Fail %S: confidence %s" (cadr check) confidence)
                  history)
            (setq result (make-llm-test-result
                          :passed-p nil
                          :reason (format "Observed contradiction: %s\n%s"
                                          (cadr check) state))
                  running nil)))
         (t
          (let* ((index (string-to-number (substring (symbol-name choice) 1)))
                 (check (nth index checks)))
            (push index verified)
            (push (format "Verify %S: confidence %s" (cadr check) confidence)
                  history)
            (llm-test--log "[Verification] %s" (car history))
            (when (= (length verified) (length checks))
              (cl-incf stage-index)
              (setq action-index 0 verified nil)
              (when (= stage-index (length stages))
                (setq result
                      (make-llm-test-result
                       :passed-p t
                       :reason (format "All planned assertions verified\n%s"
                                       (mapconcat #'identity
                                                  (reverse history) "\n")))
                      running nil))))))))
    (setq llm-test--decision-history (reverse history))
    result))

(defconst llm-test--action-extension-schema
  '(:type "object"
    :properties
    (:actions
     (:type "array" :minItems 1 :maxItems 16
      :items
      (:type "object"
       :properties
       (:kind (:type "string"
               :enum ["command" "key" "input" "wait"])
        :value (:type "string")
        :description (:type "string")
        :context (:type "string"
                  :enum ["buffer" "minibuffer" "key-prompt"]))
       :required ["kind" "value" "description" "context"]
       :additionalProperties :false)))
    :required ["actions"] :additionalProperties :false)
  "Schema for adding user operations without altering test assertions.")

(defun llm-test--extend-decision-catalog (provider emacs-info context)
  "Ask PROVIDER for missing user operations for CONTEXT in EMACS-INFO.
Only returns proposals: chat never executes operations or changes assertions."
  (unless (memq 'json-response (llm-capabilities provider))
    (error "Catalog provider does not advertise JSON schema support"))
  (let* ((llm-warn-on-nonfree nil)
         (reference (llm-test--planning-reference emacs-info "" context))
         (context (format "Active native key commands:\n%S\nNative help:\n%s\n\n%s"
                          (llm-test--decision-key-actions emacs-info)
                          (plist-get reference :docs) context))
         (prompt
          (llm-make-chat-prompt
           context
           :context
           (concat
            "Extend an Emacs decision agent's action catalog for its CURRENT "
            "goal and observed UI. Return 1 to 16 useful alternative user "
            "operations, including missing literal input. Operations are "
            "independent choices, not an ordered script. Each has kind, value, "
            "description and context. Kinds: command (interactive name without "
            "arguments), key (one Emacs kbd binding), and input (literal text "
            "without an implicit RET; context chooses its channel). Context "
            "A wait (value=\"3\", context=buffer) observes an actual pending "
            "asynchronous operation without relaunching it; otherwise omit it. "
            "is buffer, minibuffer, or key-prompt. A command that prompts needs "
            "separate input and confirmation choices. Supply those as well. "
            "Include useful navigation, recovery or help inspection when "
            "needed. Describe the operation's purpose and when it is useful. "
            "Keep original text constraints, assertions, and explicit ordering. "
            "Never change an assertion or write Elisp, eval expressions, load "
            "files, or use an evaluation command. Use real native commands. "
            "To set a variable interactively, use command set-variable (replying "
            "with the variable name, RET, then its Lisp-syntax value—double-quoted "
            "for strings—and RET). "
            "To replace incorrect minibuffer input, propose C-a and C-k "
            "before typing the new value. Literal typing inserts at point; "
            "it does not replace existing input. C-g aborts the whole command "
            "and may invalidate runtime values; it is not input clearing. "
            "Copy values from the CURRENT frame, not an older observation. "
            "The decision agent will choose and execute actions afterward.")
           :response-format llm-test--action-extension-schema
           :temperature 0))
         response failure finished
         (request
          (llm-chat-async
           provider prompt
           (lambda (value) (setq response value finished t))
           (lambda (type message)
             (setq failure (format "%s: %s" type message) finished t)))))
    (llm-test--log "[Catalog extension request]\n%s" context)
    (let ((deadline (+ (float-time) 45)))
      (while (and (not finished) (< (float-time) deadline)) (sit-for 0.1)))
    (unless finished
      (llm-cancel-request request)
      (error "Catalog extension timed out"))
    (when failure (error "Catalog extension failed: %s" failure))
    (unless (stringp response) (error "Catalog extension returned no text"))
    (llm-test--log "[Catalog extension response] %s" response)
    (let* ((object (json-parse-string response :object-type 'alist
                                    :array-type 'list))
           (items (alist-get 'actions object)))
      (or (llm-test--validated-catalog-actions emacs-info reference items)
          (error "Catalog extension contained no valid operations")))))

(defun llm-test--validated-catalog-actions (emacs-info reference items)
  "Validate ITEMS against native REFERENCE in EMACS-INFO without executing."
      (unless (and (listp items) (< (length items) 17))
        (error "Catalog proposals require 0 to 16 actions"))
      (dolist (item items)
        (unless (and (member (alist-get 'kind item)
                             '("command" "key" "input" "buffer-input" "minibuffer-input" "wait"))
                     (member (alist-get 'context item)
                             '("buffer" "minibuffer" "key-prompt")))
          (error "Invalid extension operation or context: %S" item)))
      (when emacs-info
        (let ((frame (json-parse-string (llm-test--decision-frame emacs-info)
                                        :object-type 'alist :false-object nil)))
          (when (alist-get 'input-request frame)
            (dolist (item items)
              (when (and (equal (alist-get 'kind item) "key")
                         (= (length (kbd (alist-get 'value item))) 1))
                (setf (alist-get 'context item) "key-prompt"))))))
      ;; Reuse the defensive parser, supplying an internal dummy check.
      (let (accepted)
        (dolist (item items)
          (condition-case err
              (let* ((parsed
                      (llm-test--parse-stage-plan
                       `(("instructions" . "Additional choices")
                         ("stages" . ((("goal" . "Additional choices")
                                       ("actions" . (,item))
                                       ("checks" . ("Internal validation"))))))))
                     (action (car (plist-get
                                   (car (plist-get parsed :stages)) :actions))))
                (pcase (car action)
                  ('command
                   (unless (member (symbol-name (cadr action))
                                   (plist-get reference :commands))
                     (error "Unknown command: %s" (cadr action))))
                  ('key
                   (if (equal (nth 4 action) "key-prompt")
                       (unless (= (length (kbd (cadr action))) 1)
                         (error "Prompt reply must be one key"))
                     (let ((binding
                            (read (llm-test--eval-in-emacs
                                   emacs-info
                                   (format
                                    "(with-current-buffer (window-buffer (selected-window))
                                       (let ((binding (key-binding (kbd %S))))
                                         (and (commandp binding) binding)))"
                                    (cadr action))))))
                       (unless (and (symbolp binding) binding
                                    (llm-test--user-command-p
                                     (symbol-name binding)))
                         (error "Unavailable or evaluation key: %s"
                                (cadr action)))))))
                (push action accepted))
            (error
             (llm-test--log "[Rejected catalog proposal] %S: %s"
                            item (error-message-string err)))))
        (nreverse accepted)))

(defun llm-test--review-decision-progress
    (provider emacs-info context pending)
  "Ask PROVIDER to review CONTEXT and PENDING prerequisite in EMACS-INFO.
Only observed prerequisites may be acknowledged.  Recovery proposals use the
same native validation as catalog extensions; assertions remain immutable."
  (unless (memq 'json-response (llm-capabilities provider))
    (error "Progress reviewer must advertise JSON schema support"))
  (let* ((llm-warn-on-nonfree nil)
         (reference (llm-test--planning-reference emacs-info "" context))
         (actions (copy-tree (plist-get
                              (plist-get llm-test--action-extension-schema :properties)
                              :actions) t))
         (_schema (setf (plist-get actions :minItems) 0))
         (schema (list :type "object" :properties
                       (list :status '(:type "string"
                                       :enum ["complete-prerequisite" "recover" "reconsider" "stop"])
                             :evidence '(:type "string") :actions actions)
                       :required ["status" "evidence" "actions"]
                       :additionalProperties :false))
         (prompt
          (llm-make-chat-prompt
           (format "Native help:\n%s\nActive native bindings:\n%S\n\n%s"
                   (plist-get reference :docs)
                   (llm-test--decision-key-actions emacs-info) context)
           :context
           "Review a free Emacs agent that proposes stopping. You have no execution tools. Use current visible UI and actual recorded actions. Return complete-prerequisite ONLY when the CURRENT pending observed prerequisite's requested work actually completed; cite concrete history/frame evidence. It acknowledges that prerequisite, never an original assertion. Native identity/event prerequisites cannot be bypassed. Return reconsider ONLY when original work is complete and no correction is needed, with empty actions and concrete evidence. An incorrect target, placement or edit requires recover with corrective native action proposals, never reconsider. When a proposed stop is unsupported: the decision model must judge the original assertion again; you do not pass it. A successful visible outcome is not a reason to return stop. Return recover with useful normal user command/key/literal input alternatives when required work remains or the cursor/selection is wrong. Return stop when the proposed failure is supported, a deliberately false original check is correctly false after its operations, or no useful recovery exists. Do not edit text to make a deliberately false check pass. Never change assertions, reinterpret success criteria, evaluate Elisp or suggest eval/load commands. Actions are independent proposals, not execution. Preserve exact input and explicitly required methods. Completed prompts need not remain visible; recorded input/confirmation and the resulting UI can prove completion. Interactive set-variable completes a requested setq/setq-local variable configuration even when its prompt says globally. Do not repeat already completed typing or mode toggles. Copy any needed runtime literal from the CURRENT frame. Use empty actions for complete-prerequisite, reconsider or stop."
           :response-format schema :temperature 0))
         response failure finished
         (request
          (llm-chat-async
           provider prompt
           (lambda (value) (setq response value finished t))
           (lambda (type message)
             (setq failure (format "%s: %s" type message) finished t)))))
    (llm-test--log "[Progress review request]\n%s" context)
    (let ((deadline (+ (float-time) 45)))
      (while (and (not finished) (< (float-time) deadline)) (sit-for 0.1)))
    (unless finished
      (llm-cancel-request request)
      (error "Progress review timed out"))
    (when failure (error "Progress review failed: %s" failure))
    (unless (stringp response) (error "Progress review returned no text"))
    (llm-test--log "[Progress review response] %s" response)
    (let* ((object (json-parse-string response :object-type 'alist :array-type 'list))
           (status (alist-get 'status object))
           (evidence (alist-get 'evidence object))
           (items (alist-get 'actions object)))
      (unless (and (member status '("complete-prerequisite" "recover" "reconsider" "stop"))
                   (stringp evidence) (< 0 (length evidence) 3001))
        (error "Invalid progress review"))
      (when (and (equal status "complete-prerequisite")
                 (not (eq (car pending) 'observed)))
        ;; An out-of-scope positive claim is evidence, never permission.
        (setq status "reconsider"))
      (when (and (not (equal status "recover")) items)
        (error "Completed/stopped reviews cannot propose execution"))
      (let ((accepted (llm-test--validated-catalog-actions emacs-info reference items)))
        (when (and (equal status "recover") (not accepted))
          (error "Recovery review has no valid operations"))
        (list :status (intern status) :evidence evidence :actions accepted)))))

(defun llm-test--free-action-applicable-p (action frame)
  "Whether ACTION's declared input context agrees with FRAME."
  (let ((active (alist-get 'active (alist-get 'minibuffer frame)))
        (reader (alist-get 'input-request frame))
        (selection (and (alist-get 'selection-active frame)
                        (not (alist-get 'active (alist-get 'minibuffer frame)))))
        (controls (alist-get 'selection-controls frame))
        (window (seq-find
                 (lambda (window)
                   (equal (alist-get 'number window)
                          (alist-get 'number (alist-get 'selected-window frame))))
                 (append (alist-get 'windows frame) nil))))
    (pcase (car action)
      ('wait (not (or active reader selection
                      (alist-get 'isearch-active frame))))
      ('focus-window
       (and (not (or active reader (alist-get 'isearch-active frame)))
            (not (equal (cadr action)
                        (alist-get 'number (alist-get 'selected-window frame))))
            (seq-some
             (lambda (w)
               (and (equal (cadr action) (alist-get 'number w))
                    (equal (nth 5 action) (alist-get 'buffer w))))
             (append (alist-get 'windows frame) nil))))
      ('minibuffer-input active)
      ('command (and (not (or active reader))
                     (or (not selection)
                         (member (symbol-name (cadr action))
                                 (mapcar #'cdr controls)))))
      ('buffer-input
       (and (not (or active reader selection))
            (or (not (alist-get 'read-only window))
                (alist-get 'isearch-active frame))))
      ('key (and (or (not selection)
                     (alist-get (intern (cadr action)) controls)
                     (member (cadr action) '("C-g" "C-h b" "C-h m")))
                 (pcase (nth 4 action)
              ("buffer" (not (or active reader)))
              ("minibuffer" active)
              ("key-prompt" reader)
              (_ (not reader))))))))

(defun llm-test--free-action-label (action frame)
  "Describe ACTION's actual execution semantics in FRAME."
  (pcase (car action)
    ('wait "wait/Wait 3 seconds for an ongoing asynchronous operation, then observe again. This does not start, retry or complete any command")
    ('focus-window
     (format "focus-window/Select visible window %d showing %S; current selection is %S. This changes focus, not buffer contents"
             (cadr action) (nth 5 action)
             (alist-get 'buffer (alist-get 'selected-window frame))))
    ((or 'buffer-input 'minibuffer-input)
     (format "%s/Type EXACT literal %S: %s"
             (car action) (cadr action) (nth 2 action)))
    ('command
     (format "command/Run %s interactively, without arguments; respond separately if it opens a prompt"
             (cadr action)))
    ('key
     (format "key/Send %s to %s%s%s"
             (cadr action) (or (nth 4 action) "the current UI")
             (if-let* ((binding
                        (or (nth 5 action)
                            (alist-get (intern (cadr action))
                                       (alist-get 'key-bindings frame)))))
                 (format " (currently %s)" binding) "")
             (if (and (equal (nth 4 action) "buffer") (not (nth 5 action)))
                (format "; suggested purpose: %s. Acts at the CURRENT cursor or UI; it does not automatically find that target"
                         (nth 2 action)) "")))))

(defun llm-test--confirmation-action-p (action frame)
  "Whether ACTION accepts the currently active prompt or selection in FRAME."
  (and (or (alist-get 'active (alist-get 'minibuffer frame))
           (alist-get 'selection-active frame))
       (or (and (eq (car action) 'key) (equal (cadr action) "RET"))
           (and (eq (car action) 'command)
                (equal (symbol-name (cadr action))
                       (or (alist-get 'RET (alist-get 'selection-controls frame))
                           (alist-get 'RET (alist-get 'key-bindings frame))))))))

(defun llm-test--free-history-context (history)
  "Render HISTORY with bounded ordinary snapshots and complete event evidence.
HISTORY is newest first.  Full snapshots remain in debug logs."
  (let ((snapshots 0) (characters 0) kept)
    (dolist (entry history)
      (when (or (not (and (string-prefix-p "Milestone " entry)
                         (string-match-p
                          "^Milestone [0-9]+ observed visible state:" entry)))
                (and (<= (cl-incf snapshots) 8)
                     (<= (+ characters (length entry))
                         llm-test-free-history-snapshot-budget)
                     (progn (cl-incf characters (length entry)) t)))
        (push entry kept)))
    (mapconcat #'identity kept "\n")))

(defun llm-test--free-evidence-verdict (supported contradicted)
  "Derive a verdict from independent SUPPORTED and CONTRADICTED judgments.
Neither missing evidence nor two conflicting positive judgments is a verdict."
  (when (and (llm-decision-bool-p supported)
             (llm-decision-bool-p contradicted))
    (let ((yes (llm-decision-bool-confidence supported))
          (no (llm-decision-bool-confidence contradicted))
          (threshold llm-test-free-evidence-threshold))
      (cond
       ((and (>= yes threshold) (<= no (- 1 threshold)))
        (make-llm-decision-choice :choice 'verify :confidence yes))
       ((and (>= no threshold) (<= yes (- 1 threshold)))
        (make-llm-decision-choice :choice 'fail :confidence no))))))

(defun llm-test--free-action-appropriate-p (provider action frame context)
  "Independently check ACTION against FRAME and original CONTEXT with PROVIDER."
  (let* ((selected (alist-get 'selected-window frame))
         (window (seq-find
                  (lambda (w) (equal (alist-get 'number w)
                                     (alist-get 'number selected)))
                  (append (alist-get 'windows frame) nil)))
         (answer
          (alist-get
           'appropriate
           (llm-decide
            provider
            (list (make-llm-question-bool
                   :name 'appropriate
                   :instructions
                   (format "Would this ONE proposed action advance the CURRENT original work, or useful exploration/recovery, given its ACTUAL native effect and target? Proposed action: %s. CURRENT selected UI: %S; cursor row: %S; CURRENT prompt: %S. Check the action itself, not whether the entire goal or assertion is complete. A row-dependent edit must affect the requested item NOW; a suggested purpose does not automatically navigate there. A reply must belong to the actual current field. Navigation/help that establishes missing evidence is useful. Reject incorrect targets, wrong input fields, repeated completed typing/toggles and waits without pending work. A proposal is not execution."
                           (llm-test--free-action-label action frame) selected
                           (alist-get 'point-line-text window)
                           (alist-get 'minibuffer frame))
                   :true-description "This action is appropriate now."
                   :false-description "Do not execute it in the current UI state."))
            context))))
    (and (llm-decision-bool-p answer)
         (>= (llm-decision-bool-confidence answer)
             llm-test-free-evidence-threshold))))

(defun llm-test--free-action-catalog (emacs-info stage pool frame)
  "Combine STAGE suggestions, POOL inputs and FRAME bindings in EMACS-INFO."
  (let* ((reader (alist-get 'input-request frame))
         (context (cond (reader "key-prompt")
                        ((alist-get 'active (alist-get 'minibuffer frame))
                         "minibuffer")
                        (t "buffer")))
         (actions
          (append (plist-get stage :actions) pool
                  (cl-loop for w in (append (alist-get 'windows frame) nil)
                           collect (list 'focus-window (alist-get 'number w)
                                         "Select this visible window" nil
                                         "window" (alist-get 'buffer w)))
                  (cl-loop for requirement in (plist-get stage :requirements)
                           when (memq (car requirement) '(command mode-enabled))
                           collect (list 'command (intern (cadr requirement))
                                         "Suggested native operation"
                                         nil "buffer"))
                  (cl-loop for requirement in (plist-get stage :requirements)
                           when (memq (car requirement)
                                      '(buffer-input minibuffer-input))
                           collect (list (car requirement) (cadr requirement)
                                         "Suggested literal input" nil
                                         (if (eq (car requirement) 'buffer-input)
                                             "buffer" "minibuffer"))))))
    (unless reader
      (dolist (binding (llm-test--decision-key-actions emacs-info))
        (when (and (llm-test--user-command-p (cdr binding))
                   ;; Avoid splitting probability across an identical command
                   ;; and its native key alias.  Explicit planned keys remain.
                   (not (seq-some
                         (lambda (a)
                           (and (eq (car a) 'command)
                                (equal (symbol-name (cadr a)) (cdr binding))))
                         actions)))
          (setq actions
                (append actions
                        (list (list 'key (car binding)
                                    (format "Native %s (%s)"
                                            (cdr binding) (car binding))
                                    nil context (intern (cdr binding)))))))))
    (let (seen result)
      (dolist (action actions)
        (when (and (llm-test--free-action-applicable-p action frame)
                   (not (member (list (car action) (cadr action)
                                      (nth 4 action)) seen)))
          (push (list (car action) (cadr action) (nth 4 action)) seen)
          (push action result)))
      (nreverse result))))

(defun llm-test--free-observation (frame)
  "Retain compact visible FRAME evidence for later intermediate assertions."
  (list (cons 'selected-window (alist-get 'selected-window frame))
        (cons 'windows
              (mapcar
               (lambda (window)
                 (seq-filter
                  (lambda (entry)
                    (memq (car entry)
                          '(number buffer mode header-line read-only point point-line point-column
                            point-line-text visible-start visible-end point-min
                            point-max display-transformed highlights lines)))
                  window))
               (append (alist-get 'windows frame) nil)))
        (cons 'isearch-active (alist-get 'isearch-active frame))
        (cons 'selection-active (alist-get 'selection-active frame))
        (cons 'selection-controls (alist-get 'selection-controls frame))
        (cons 'minibuffer (alist-get 'minibuffer frame))
        (cons 'input-request (alist-get 'input-request frame))))

(defun llm-test--free-operation-ledger (suggestions executed)
  "Annotate SUGGESTIONS with actual occurrence counts in EXECUTED actions."
  (mapconcat
   (lambda (action)
     (format "%S -- executed %d times"
             action
             (cl-count (seq-take action 2) executed :test #'equal)))
   (seq-remove (lambda (a) (memq (car a) '(verify progress))) suggestions) "\n"))

(defun llm-test--free-suggestion-matches-p (suggestion action)
  "Whether ACTION implements SUGGESTION for advisory progress tracking."
  (or (equal (seq-take suggestion 2) (seq-take action 2))
      (and (eq (car suggestion) 'command) (eq (car action) 'key)
           (eq (cadr suggestion) (nth 5 action)))
      (and (eq (car suggestion) 'request-input)
           (memq (car action) '(buffer-input minibuffer-input))
           (equal (nth 4 suggestion) (nth 4 action)))))

(defun llm-test--prerequisite-evidence-p
    (requirement frame action &optional input-seen)
  "Match REQUIREMENT against FRAME or the newly executed ACTION.
INPUT-SEEN records typing during this prerequisite phase.  Use only exported
UI facts and actual operation events, never model-generated predicates.
Command scheduling is invocation evidence, not outcome evidence."
  (let* ((kind (car requirement)) (value (cadr requirement))
         (selected (alist-get 'selected-window frame))
         (window (seq-find
                  (lambda (w) (equal (alist-get 'number w)
                                     (alist-get 'number selected)))
                  (append (alist-get 'windows frame) nil))))
    (pcase kind
      ((or 'selected-buffer 'selected-buffer-prefix 'selected-buffer-suffix)
       (and (not (alist-get 'active (alist-get 'minibuffer frame)))
            (let ((name (alist-get 'buffer selected)))
              (and (stringp name)
                   (pcase kind
                     ('selected-buffer (equal value name))
                     ('selected-buffer-prefix (string-prefix-p value name))
                     ('selected-buffer-suffix (string-suffix-p value name)))))))
      ('mode-enabled
       (and window
            (or (equal value (alist-get 'mode window))
                (member value (append (alist-get 'minor-modes window) nil)))))
      ('command
       (or (seq-some (lambda (event)
                       (equal value (alist-get 'command event)))
                     (alist-get 'command-events frame))
           (and action
                (equal value (if (eq (car action) 'command)
                                 (symbol-name (cadr action))
                               (when (and (eq (car action) 'key) (nth 5 action))
                                 (symbol-name (nth 5 action))))))))
      ('key (and (eq kind (car action)) (equal value (cadr action))))
      ((or 'buffer-input 'minibuffer-input)
       (or (and (eq kind (car action)) (equal value (cadr action)))
           (and input-seen
                (if (eq kind 'minibuffer-input)
                    (let ((input (alist-get 'input (alist-get 'minibuffer frame))))
                      (and (stringp input)
                           (string-match-p (regexp-quote value) input)))
                  (and window (not (alist-get 'display-transformed window))
                       (string-match-p
                        (regexp-quote value)
                        (mapconcat #'identity
                                   (append (alist-get 'lines window) nil) ""))))))))))

(defun llm-test--free-action-with-binding (action frame)
  "Attach the actual native command to key ACTION using FRAME evidence."
  (if (and (eq (car action) 'key) (not (nth 5 action)))
      (let ((binding (alist-get (intern (cadr action))
                                (alist-get 'key-bindings frame))))
        (if (and (stringp binding) (llm-test--user-command-p binding))
            (append action (list (intern binding))) action))
    action))

(defun llm-test--run-free-decision-test
    (provider emacs-info setup test plan)
  "Let PROVIDER pursue PLAN goals freely through EMACS-INFO.
SETUP and TEST supply the original specification.  Request missing choices
from chat without exposing execution tools."
  (let* ((stages (plist-get plan :stages))
         (suggestions (cl-loop for stage in stages
                               append (plist-get stage :actions)))
         (pool (seq-remove (lambda (a) (memq (car a) '(verify progress))) suggestions))
         (stage-index 0) (check-index 0) (step 0) (extensions 0) (reviews 0)
         (completed-suggestions nil) (requirement-index 0)
         (last-action nil) (input-seen nil) (command-sequence 0)
         (history nil) (executed nil) (seen nil) (last-observation nil)
         (last-state nil) (result nil) (last-input-state nil)
         (work-proof nil) (actions-since-progress 0) (declined-actions 0)
         (print-escape-newlines t))
    (llm-test--eval-in-emacs
     emacs-info
     (format "(setq llm-test--observed-keys '%S llm-test--observed-modes '%S
                     llm-test--record-command-events t
                     llm-test--command-sequence 0 llm-test--command-events nil)"
             (delete-dups (cl-loop for a in suggestions when (eq (car a) 'key)
                                   collect (cadr a)))
             (delete-dups
              (append (llm-test--decision-named-commands (concat setup "\n" test))
                      (cl-loop for a in suggestions
                               when (and (eq (car a) 'command)
                                         (string-suffix-p "-mode"
                                                          (symbol-name (cadr a))))
                               collect (cadr a))))))
    (while (and (not result) (< step llm-test-decision-max-actions))
      (cl-incf step)
      (let* ((state (llm-test--decision-frame emacs-info))
             (frame (json-parse-string state :object-type 'alist
                                       :false-object nil :null-object nil))
             (events (seq-filter
                      (lambda (event) (> (alist-get 'sequence event) command-sequence))
                      (append (alist-get 'command-events frame) nil)))
             (_events
              (progn
                (dolist (event events)
                  (push (format "Native command invoked: %s"
                                (alist-get 'command event)) history)
                  (setq command-sequence
                        (max command-sequence (alist-get 'sequence event))))
                (setf (alist-get 'command-events frame) events)))
             (stage (nth stage-index stages))
             (checks (seq-filter (lambda (a) (eq (car a) 'verify))
                                 (plist-get stage :actions)))
             (check (nth check-index checks))
             (assertion-source
              (mapconcat
               (lambda (id)
                 (or (cdr (assoc id (llm-test--spec-source-lines setup test))) ""))
               (nth 5 check) "\n"))
             (mandatory
              (seq-filter (lambda (r)
                            (and (llm-test--mandatory-operation-p r setup test)
                                 (llm-test--operation-before-check-p r check)))
                          (plist-get stage :requirements)))
             (advice (append
                      (seq-difference (plist-get stage :requirements) mandatory #'equal)
                      (seq-filter (lambda (a) (eq (car a) 'progress))
                                  (plist-get stage :actions))))
             (requirements
              (append mandatory
                      (when (null checks)
                        (list (list 'observed
                                    (format "Perform the original requested work for goal: %s"
                                            (plist-get stage :goal)))))))
             (_progress
              (while (and (< requirement-index (length requirements))
                          (llm-test--prerequisite-evidence-p
                           (nth requirement-index requirements) frame last-action input-seen))
                (let ((requirement (nth requirement-index requirements)))
                  (push (format "Prerequisite %d complete from UI/event evidence: %S"
                                (1+ requirement-index) requirement) history)
                  (llm-test--log "[Prerequisite complete] %S" requirement)
                  (unless (memq (car requirement) '(selected-buffer selected-buffer-prefix
                                                         selected-buffer-suffix mode-enabled))
                    (setq last-action nil))
                  (when (eq (car requirement) 'command)
                    (let ((event (seq-find
                                  (lambda (event)
                                    (equal (cadr requirement)
                                           (alist-get 'command event))) events)))
                      (when event
                        (setq events
                              (seq-filter
                               (lambda (later)
                                 (> (alist-get 'sequence later)
                                    (alist-get 'sequence event))) events)))
                      (setf (alist-get 'command-events frame) events))))
                (cl-incf requirement-index)
                (setq actions-since-progress 0 declined-actions 0)
                (setq input-seen nil)))
             (pending-requirement (nth requirement-index requirements))
             (advance (and (not pending-requirement) (null checks)))
             (verdict-choices
              (cond
               ((eq (car pending-requirement) 'observed)
                `((complete . ,(format "Complete: this requested work was performed: %s"
                                       (cadr pending-requirement)))
                  (continue . "Continue: this required work or its evidence is still missing")))
               (pending-requirement nil)
               (t `((verify . ,(format "Verify/%s" (cadr check)))
                    (fail . ,(format "Fail/Observed contradiction: %s" (cadr check)))
                    (continue . "Continue: assertion evidence is still missing")))))
             (suggested (seq-remove (lambda (a) (memq (car a) '(verify progress)))
                                    (plist-get stage :actions)))
             (next-suggestion-index
              (cl-loop for i from 0 below (length suggested)
                       unless (memq i completed-suggestions) return i))
             (next-suggestion (and next-suggestion-index
                                   (nth next-suggestion-index suggested)))
             (observation (llm-test--free-observation frame))
             (input-state (list (alist-get 'minibuffer frame)
                                (alist-get 'selection-active frame)
                                (mapcar (lambda (w) (alist-get 'header-line w))
                                        (append (alist-get 'windows frame) nil))))
             (catalog (llm-test--free-action-catalog
                       emacs-info stage pool frame))
             (catalog
              (seq-remove
               (lambda (a) (and (not (eq (car a) 'wait))
                                (>= (cl-count (list stage-index observation
                                                   (seq-take a 2))
                                             seen :test #'equal) 2))) catalog))
             (choices
              (append
               (cl-loop for a in catalog for i from 0
                        collect (cons (intern (format "a%d" i))
                                      (llm-test--free-action-label a frame)))
               (when next-suggestion
                 '((skip . "Skip the NEXT route suggestion because its precise purpose is already satisfied or its reply prompt is absent; only guidance advances; original assertions and explicit operations remain mandatory")))
               (when (< extensions llm-test-decision-max-extensions)
                 '((extend . "Request new actions or EXACT literal input from chat: the needed visible value is not present among the input choices, or an operation is missing")))
               '((stuck . "Stop: no useful operation remains and the goal cannot be judged")))))
        (if advance
            (progn
              (push (format "Prerequisite goal complete: %s" (plist-get stage :goal)) history)
              (cl-incf stage-index)
              (setq check-index 0 completed-suggestions nil requirement-index 0
                    input-seen nil last-action nil actions-since-progress 0
                    declined-actions 0)
              (when (= stage-index (length stages))
                (setq result
                      (make-llm-test-result
                       :passed-p t
                       :reason (format "All goals verified freely\n%s"
                                       (mapconcat #'identity (reverse history) "\n"))))))
          (unless (equal observation last-observation)
            (push (format "Milestone %d observed visible state: %S"
                          (1+ stage-index) observation) history))
          (unless (equal input-state last-input-state)
            (push (format "UI input/status transition: %S" input-state) history))
          (setq last-input-state input-state)
          (setq last-observation observation last-state state last-action nil)
          (let* ((context
                  (format "%s\nOriginal setup:\n%s\nOriginal test:\n%s\nInstructions:\n%s\nSuggested operations with ACTUAL execution counts (alternatives, not a fixed script):\n%s\nPast EXECUTED actions, judgments and observations:\n%s\nCURRENT goal %d/%d: %s\nExplicit operations and work-only goal evidence: %S\nPlanner advice (revisable, never a completion checklist): %S\nCompleted prerequisites: %d/%d\nCURRENT pending prerequisite: %S\nCURRENT assertion%s: %s\nAuthoritative original source for this assertion:\n%s\nNEXT SUGGESTED operation (guidance, not a restriction): %S\nCURRENT frame:\n%s"
                          llm-test--decision-observation-guide setup test
                          (plist-get plan :instructions)
                          (llm-test--free-operation-ledger
                           suggestions executed)
                          (llm-test--free-history-context history)
                          (1+ stage-index) (length stages) (plist-get stage :goal)
                          requirements advice requirement-index (length requirements) pending-requirement
                          (if pending-requirement " (LOCKED until prerequisites complete)" "")
                          (cadr check) assertion-source next-suggestion state))
                 (answers
                  (llm-decide
                   provider
                   (append
                    (when (or (alist-get 'active (alist-get 'minibuffer frame))
                              (alist-get 'selection-active frame))
                      (list (make-llm-question-bool
                             :name 'confirmation
                             :instructions
                             (if (alist-get 'active (alist-get 'minibuffer frame))
                                 (format "Is the reply %S appropriate for the CURRENT prompt %S? Current input cursor offset: %S. Suggested purposes of this exact literal are %S; these are advice, and must match the actual prompt. Judge this prompt only, not a later field or the entire operation. Later work need not be complete."
                                         (alist-get 'input (alist-get 'minibuffer frame))
                                         (alist-get 'prompt (alist-get 'minibuffer frame))
                                         (alist-get 'point-index (alist-get 'minibuffer frame))
                                         (mapcar (lambda (a) (nth 2 a))
                                                 (seq-filter
                                                  (lambda (a)
                                                    (and (eq (car a) 'minibuffer-input)
                                                         (equal (cadr a)
                                                                (alist-get 'input
                                                                           (alist-get 'minibuffer frame)))))
                                                  catalog)))
                               (format "Is the CURRENT visible selection or placement appropriate for this requested goal: %s? Check its target, location and level before accepting. Acceptance can open a LATER title or data prompt: do not require that future input now. Judge this selection only; a suggested confirmation is not evidence that its preview is correct."
                                       (plist-get stage :goal)))
                             :true-description "The current preview/input is appropriate; it may be accepted."
                             :false-description "Adjust the current UI selection or input before accepting.")))
                    (when (and verdict-choices (not pending-requirement))
                      (list
                       (make-llm-question-bool
                        :name 'work
                        :instructions
                        (concat
                         (llm-test--original-work-scope setup test check) "\n\n"
                         "Have the ORIGINAL requested operations leading to the CURRENT assertion actually completed? Its cited original source defines the stopping point: later operations are not required before an earlier transient check. When no source metadata exists, use the current goal.  Identify the work from original setup/test, not guessed requirements or assertion truth. Use actual action events and observed effects. For a deliberately false assertion the requested transition must still happen before judging it. Initial text already satisfying an assertion does not prove its requested edit happened. Supplied startup facts require no repeated work. A goal that only checks prior work may use the recorded earlier evidence. Ignore incidental route choices and incorrect planner channels; equivalent native actions are allowed unless the original names a specific method. Setting a variable via interactive commands such as set-variable (or make-local-variable) completes a requested setq or setq-local configuration even when the prompt says globally.")
                        :true-description
                        "Every originally requested operation for this goal has completed with actual evidence."
                        :false-description
                        "An original operation is still missing; continue acting even if its assertion currently appears true.")))
                    (when (and verdict-choices (not pending-requirement))
                      (list
                       (make-llm-question-bool
                        :name 'supported
                        :instructions
                        (format "Is this assertion supported by direct visible evidence: %s? Its authoritative source is: %s. Judge this fact only, not action readiness, the entire goal or future goals. Use the CURRENT frame for final postconditions after their operations; old prompts or previews in history do not describe the current UI. Use the appropriate recorded phase for a cited earlier transient check. Missing evidence is not support."
                                (cadr check) assertion-source)
                        :true-description "Direct UI evidence supports the original assertion."
                        :false-description "The assertion is false or its evidence is missing.")
                       (make-llm-question-bool
                        :name 'contradicted
                        :instructions
                        (format "Does direct visible evidence CONTRADICT this assertion: %s? Its authoritative source is: %s. Judge this fact only, not missing operations, the entire goal or future goals. An absent observation or unfinished operation is not a contradiction. Old prompts/previews do not describe the current UI. Respect the assertion's original temporal phase."
                                (cadr check) assertion-source)
                        :true-description "Direct UI evidence contradicts the assertion."
                        :false-description "There is no direct visible contradiction.")))
                    (when verdict-choices
                      (list (make-llm-question-choice
                             :name 'verdict
                             :choices verdict-choices
                             :instructions
                             (if pending-requirement
                                 "Judge ONLY the CURRENT pending prerequisite using actual actions, native invocation events, and current or recorded frames. Complete means its original requested work has happened; it does not pass or fail a test assertion. Previously visible prompts and input need not remain visible after completion. A reply can be complete after its prompt closes: use the recorded typing, confirmation, and resulting UI as evidence. Interactive variable-setting commands such as set-variable complete a requested setq or setq-local variable configuration even when the prompt says globally. Do not judge the locked or absent assertion. Continue only when that prerequisite work or its evidence is still missing."
                             "Judge ONLY the CURRENT assertion and CURRENT goal using the ACTUAL execution ledger and current or recorded observations. The ORIGINAL assertion and its temporal scope are authoritative over a planner paraphrase. For an original check of an earlier transient phase, use its recorded frame at that point even if the UI subsequently changed. Final postconditions use the current frame AFTER their operations, never the initial or intermediate state. Do not repeat an operation to recreate a past check and never use a pre-edit frame to pass a post-edit assertion. A visibly true goal is not complete when its explicitly requested runtime operations are missing. Already-provided startup facts are preconditions, not extra work to repeat or rediscover. Later goals do not need to be completed before this intermediate assertion; do not perform later-goal operations while checking it. Verify only when requested operations have completed and evidence supports it. Fail only for an observed contradiction AFTER the intended required actions have actually completed. Selecting the wrong navigation target is an unfinished operation, not a completed selection of the requested target: Continue and recover. A missing positive outcome while permitted work or recovery remains is Continue. Preserve deliberately false assertions after their correct operations; do not edit text to force them true. Suggested operations may be replaced by equivalent user actions, but every explicitly requested operation must happen. Never change a false assertion to make it pass. When a pending observed prerequisite is shown, judge ONLY that positive prerequisite outcome; complete acknowledges it, not the original assertion."))))
                    (list (make-llm-question-choice
                           :name 'action :choices choices
                           :instructions
                           "If the CURRENT assertion is not yet ready to judge, choose any useful user operation toward the CURRENT goal. Use the NEXT SUGGESTED operation ONLY when its actual binding, effect and current target agree with the observed UI. Descriptions are guesses, not proof of preconditions. Discard advice that claims buffer-cursor movement controls a different active UI selection. Before confirming a placement, selection or edit, inspect the actual preview/target and choose the active controls that change it. You may choose any alternative for exploration or recovery. Suggestions and planner advice are revisable; only original operations and assertions constrain completion. Discard incorrect input channels and intermediate-state guesses when the actual UI differs. Navigate, recover, inspect help or substitute native actions when needed. Before opening a command prompt, complete the specified positioning and setup. Preserve explicit ordering and requested key actions. Do not repeat completed typing or mode toggles. Use history and the observed cursor to avoid overshooting. Before a row-, heading-, or selection-dependent command, compare point-line-text with the requested target. Navigate when the cursor is on another item; do not activate the wrong row. A key may have different effects in different modes. Input choices type their EXACT quoted text; their descriptions do not substitute observed values into them. If the needed visible value differs from every input literal, request expansion. Do not type descriptive placeholders. Request expansion only when necessary input or operations are missing. When an explicit command/key or original work-only goal is pending, complete it first; the original assertion is locked. Other planner advice is not a prerequisite. Complete it through real actions, not by skipping route guidance.")))
                   context))
                 (verdict
                  (if (and (not pending-requirement)
                           (assq 'supported answers) (assq 'contradicted answers))
                      (llm-test--free-evidence-verdict
                       (alist-get 'supported answers) (alist-get 'contradicted answers))
                    (alist-get 'verdict answers)))
                 (work (alist-get 'work answers))
                 (work-ready
                  (or pending-requirement
                      (equal work-proof (list stage-index (llm-test--original-work-scope setup test check) observation))
                      (and (llm-decision-bool-p work)
                           (> (llm-decision-bool-confidence work) 0.5))))
                 (answer
                  (if (and work-ready (llm-decision-choice-p verdict)
                           (assq (llm-decision-choice-choice verdict) verdict-choices)
                           (memq (llm-decision-choice-choice verdict) '(complete verify fail))
                           (>= (llm-decision-choice-confidence verdict)
                               llm-test-decision-min-confidence))
                      verdict (alist-get 'action answers)))
                 (choice (and (llm-decision-choice-p answer)
                              (llm-decision-choice-choice answer)))
                 (confidence (and (llm-decision-choice-p answer)
                                  (llm-decision-choice-confidence answer)))
                 (minimum (if (assq choice choices)
                              llm-test-free-action-min-confidence
                            llm-test-decision-min-confidence)))
            (llm-test--log "[Free decision context %d]\n%s" step context)
            (llm-test--log "[Free decision choices] %S" choices)
            (llm-test--log "[Original work ready] %S; answer: %S" work-ready work)
            (when (and (assq choice choices)
                       (string-prefix-p "a" (symbol-name choice))
                       (llm-test--confirmation-action-p
                        (nth (string-to-number (substring (symbol-name choice) 1))
                             catalog) frame)
                       (not (and (llm-decision-bool-p (alist-get 'confirmation answers))
                                 (let* ((mb (alist-get 'minibuffer frame))
                                        (conf (llm-decision-bool-confidence
                                               (alist-get 'confirmation answers))))
                                   (if (and (alist-get 'active mb)
                                            (not (alist-get 'selection-active frame))
                                            (> (or (alist-get 'input-length mb) 0) 0))
                                       (> conf 0.5)
                                     (>= conf llm-test-free-evidence-threshold))))))
              (let* ((controls (alist-get 'selection-controls frame))
                     (alternatives
                      (seq-remove
                       (lambda (entry)
                         (and (string-prefix-p "a" (symbol-name (car entry)))
                              (let ((a (nth (string-to-number
                                             (substring (symbol-name (car entry)) 1))
                                            catalog)))
                                (or (llm-test--confirmation-action-p a frame)
                                    (and (alist-get 'selection-active frame)
                                         (not
                                          (or (eq (car a) 'focus-window)
                                              (and (eq (car a) 'key)
                                                   (alist-get (intern (cadr a)) controls))
                                              (and (eq (car a) 'command)
                                                   (member (symbol-name (cadr a))
                                                           (mapcar #'cdr controls))))))))))
                       choices))
                     (retry (alist-get
                             'action
                             (llm-decide provider
                                         (list (make-llm-question-choice
                                                :name 'action :choices alternatives
                                                :instructions
                                                "The current UI is not ready to accept. Use its actual active controls to adjust the preview/input, or cancel/recover. Buffer cursor movement does not move a different widget selection."))
                                         context))))
                (llm-test--log "[Confirmation deferred] %S; alternatives %S"
                               (alist-get 'confirmation answers) alternatives)
                (setq choice (and (llm-decision-choice-p retry)
                                  (llm-decision-choice-choice retry))
                      confidence (and (llm-decision-choice-p retry)
                                      (llm-decision-choice-confidence retry)))
                (unless (assq choice alternatives) (setq choice 'stuck))))
            (llm-test--log "[Free decision %d] %s (%s)" step choice confidence)
            (when (or (not (or (assq choice choices) (and (assq choice verdict-choices)
                                                          (memq choice '(complete verify fail))
                                                          work-ready))) (not confidence)
                                                          (< confidence minimum))
              (setq choice 'extend))
            (when (and llm-test-free-check-actions (assq choice choices)
                       (string-prefix-p "a" (symbol-name choice)))
              (let ((action (nth (string-to-number
                                 (substring (symbol-name choice) 1)) catalog)))
                (unless (llm-test--free-action-appropriate-p
                         provider action frame context)
                  (dotimes (_ 2)
                    (push (list stage-index observation (seq-take action 2)) seen))
                  (cl-incf declined-actions)
                  (push (format "Action proposal declined, NOT executed: %S at UI %S"
                                action (alist-get 'selected-window frame)) history)
                  (llm-test--log "[Action proposal declined] %S" action)
                  (setq choice 'reviewed))))
            (when (and (or (memq choice '(stuck fail))
                           (>= declined-actions 3)
                           (and (> llm-test-free-review-after-actions 0)
                                (not (memq choice '(complete verify fail)))
                                (>= actions-since-progress
                                    llm-test-free-review-after-actions))
                           (and (eq choice 'extend)
                                (>= extensions llm-test-decision-max-extensions)))
                       (< reviews llm-test-decision-max-reviews))
              (cl-incf reviews)
              (condition-case err
                  (let ((review (llm-test--review-decision-progress
                                 (llm-test--planner-provider) emacs-info
                                 (format "%s\nProposed next decision: %s\nUI actions since last goal/check progress: %d. Review whether this route still advances the original work; propose native recovery when it repeats or changes the wrong target."
                                         context choice actions-since-progress)
                                 (or pending-requirement
                                     (when (not work-ready)
                                       (list 'observed
                                             (llm-test--original-work-scope
                                              setup test check)))))))
                    (push (format "Progress review: %S" review) history)
                    (pcase (plist-get review :status)
                      ('reconsider (setq choice 'reviewed))
                      ('complete-prerequisite
                       (if pending-requirement
                           (setq choice 'complete)
                         (setq work-proof (list stage-index (llm-test--original-work-scope setup test check) observation)
                               choice 'reviewed)))
                      ('recover
                       (setq pool (append (plist-get review :actions) pool)
                             choice 'reviewed))))
                (error (push (format "Progress review error: %s"
                                     (error-message-string err)) history))))
            (pcase choice
              ('reviewed nil)
              ('complete
               (push (format "Prerequisite %d observed: %S"
                             (1+ requirement-index) pending-requirement) history)
               (cl-incf requirement-index)
               (setq actions-since-progress 0 declined-actions 0))
              ('skip
               (push next-suggestion-index completed-suggestions)
               (push (format "Skipped route suggestion: %S" next-suggestion) history))
              ('stuck
               (setq result (make-llm-test-result
                             :passed-p nil :reason "No useful action remains")))
              ('extend
               (if (>= extensions llm-test-decision-max-extensions)
                   (setq result (make-llm-test-result
                                 :passed-p nil :reason "Catalog expansion budget exhausted"))
                 (cl-incf extensions)
                 (let ((extra (llm-test--extend-decision-catalog
                               (llm-test--planner-provider) emacs-info context)))
                   (setq pool (append extra pool))
                   (push (format "Requested catalog expansion %d: %S"
                                 extensions extra) history))))
              ('fail
               (setq result (make-llm-test-result
                             :passed-p nil
                             :reason (format "Observed contradiction: %s\n%s"
                                             (cadr check) state))))
              ('verify
               (push (format "Verify %S: confidence %s" (cadr check) confidence)
                     history)
               (cl-incf check-index)
               (setq actions-since-progress 0 declined-actions 0)
               (when (= check-index (length checks))
                 (cl-incf stage-index)
                 (setq check-index 0 completed-suggestions nil
                       requirement-index 0 input-seen nil)
                 (when (= stage-index (length stages))
                   (setq result (make-llm-test-result
                                 :passed-p t
                                 :reason (format "All goals verified freely\n%s"
                                                 (mapconcat #'identity
                                                            (reverse history) "\n")))))))
              (_
               (let ((action (nth (string-to-number (substring (symbol-name choice) 1))
                                  catalog)))
                 (push (list stage-index observation (seq-take action 2)) seen)
                 (condition-case err
                     (let ((outcome (llm-test--decision-act emacs-info action)))
                       (when-let* ((index
                                    (cl-loop for a in suggested for i from 0
                                             when (and
                                                   (not (memq i completed-suggestions))
                                                   (llm-test--free-suggestion-matches-p
                                                    a action))
                                             return i)))
                         (push index completed-suggestions))
                       (setq last-action (llm-test--free-action-with-binding action frame))
                       (when (and pending-requirement
                                  (eq (car pending-requirement) (car action))
                                  (memq (car action) '(buffer-input minibuffer-input)))
                         (setq input-seen t))
                       (push (seq-take action 2) executed)
                       (unless (eq (car action) 'wait)
                         (cl-incf actions-since-progress))
                       (push (format "Action %S at selected UI %S => %s"
                                     action (alist-get 'selected-window frame) outcome)
                             history)
                       (llm-test--log "[Free decision action] %S => %s" action outcome)
                       (sit-for 0.1))
                   (error (push (format "Execution error: %s"
                                        (error-message-string err)) history))))))))))
    (setq llm-test--decision-history (reverse history))
    (or result (make-llm-test-result
                :passed-p nil
                :reason (format "Free decision action budget exhausted\n%s"
                                last-state)))))

(defun llm-test--run-decision-test (provider emacs-info setup test &optional plan)
  "Execute PLAN or a native catalog through PROVIDER in EMACS-INFO.
SETUP and TEST supply the original specification."
  (if (plist-get plan :stages)
      (if llm-test-free-decision-actions
          (llm-test--run-free-decision-test provider emacs-info setup test plan)
        (llm-test--run-stage-decision-test provider emacs-info setup test plan))
    (llm-test--run-catalog-decision-test provider emacs-info setup test plan)))

(defun llm-test--run-test-async (provider prompt iteration suggestions callback)
  "Run one async iteration of the agent loop.
PROVIDER is the LLM provider.  PROMPT is the chat prompt with tools.
ITERATION is the current iteration count.  SUGGESTIONS is the shared
list accumulating improvement suggestions.  CALLBACK is called with
an `llm-test-result' when the agent reaches a verdict or hits the
iteration limit."
  (if (> iteration llm-test-max-iterations)
      (funcall callback
               (make-llm-test-result
                :passed-p nil
                :reason (format "Agent did not reach a verdict after %d iterations"
                                llm-test-max-iterations)
                :suggestions (cdr suggestions)))
    (let ((start-time (float-time))
          (llm-warn-on-nonfree nil))
      (llm-test--log "\n========== Iteration %d ==========" iteration)
      (when (= iteration 1)
        (let* ((interactions (llm-chat-prompt-interactions prompt))
               (user-msg (llm-chat-prompt-interaction-content (car interactions))))
          (llm-test--log "[User Message]\n%s" user-msg)))
      (llm-test--log "[Calling LLM...]")
      (llm-chat-async
       provider prompt
       (lambda (result)
         (let ((reasoning (if (plistp result) (plist-get result :reasoning) nil))
               (text (if (plistp result) (plist-get result :text) result))
               (tool-results (if (plistp result) (plist-get result :tool-results) nil)))
           (llm-test--log "[LLM Response (%.1fs)]"
                          (- (float-time) start-time))
           (when reasoning
             (llm-test--log "[Agent Reasoning]\n%s" reasoning))
           (when (and text (not (equal text "")))
             (llm-test--log "[Agent Text]\n%s" text))
           (when tool-results
             (llm-test--log "[Tool Results Summary]\n  %s"
                            (mapconcat (lambda (tr) (format "%s" (car tr)))
                                       tool-results ", ")))
           (let* (;; TODO: The tool identifier may come back as strings or symbols.  The
                  ;; underlying cause of this needs to be fixed.
                  (pass-result (assoc-default "pass-test" tool-results))
                  (fail-result (assoc-default "fail-test" tool-results)))
             (cond
              (pass-result
               (llm-test--log "\n========== PASS ==========\n  %s" pass-result)
               (funcall callback
                        (make-llm-test-result :passed-p t :reason pass-result
                                              :suggestions (cdr suggestions))))
              (fail-result
               (llm-test--log "\n========== FAIL ==========\n  %s" fail-result)
               (funcall callback
                        (make-llm-test-result :passed-p nil :reason fail-result
                                              :suggestions (cdr suggestions))))
              (t
               (llm-test--run-test-async provider prompt (1+ iteration)
                                         suggestions callback))))))
       (lambda (_ err)
         (llm-test--log "[LLM Error (%.1fs)]: %s"
                        (- (float-time) start-time)
                        err)
         (funcall callback
                  (make-llm-test-result
                   :passed-p nil
                   :reason (format "LLM error: %s" err)
                   :suggestions (cdr suggestions))))
       t))))

(defun llm-test--run-test (provider emacs-info group-setup test-spec)
  "Run a single test using PROVIDER against EMACS-INFO.
GROUP-SETUP is the setup string for the test group.
TEST-SPEC is an `llm-test-spec' struct.
Returns an `llm-test-result'.  Processes async events while waiting
so that Emacs remains responsive."
  (let* ((debug-file (when (eq (llm-test--resolve-debug) 'file)
                       (make-temp-file (expand-file-name "llm-test-debug-" default-directory) nil ".log")))
         (user-message (format "Setup instructions:\n%s\n\nTest to execute:\n%s"
                               group-setup
                               (llm-test-spec-description test-spec)))
         (suggestions (list nil))
         (tools (llm-test--apply-tool-wrapping
                 (llm-test--make-tools emacs-info suggestions)
                 emacs-info))
         (prompt (let ((llm-warn-on-nonfree nil))
                   (llm-make-chat-prompt
                    user-message
                    :context llm-test--system-prompt
                    :tools tools)))
         (llm-test--decision-history nil)
         (llm-test-planner-provider
          (if (and llm-test-plan-decision-actions llm-test-free-decision-actions)
              (llm-test--planner-provider provider)
            llm-test-planner-provider))
         (decision-plan nil)
         (done nil)
         (final-result nil))
    ;; Set global variables so async callbacks (process filters) can see them.
    (setq llm-test--current-debug-file debug-file
          llm-test--start-time (float-time))
    (when debug-file
      (message "llm-test debug log: %s" (expand-file-name debug-file)))
    (llm-test--log "======================================")
    (llm-test--log "Test: %s" (llm-test-spec-description test-spec))
    (llm-test--log "======================================")
    (when-let* ((decision-provider (llm-test--decision-provider)))
      (condition-case err
          (progn
            (when llm-test-plan-decision-actions
              (let ((attempt 0) problem)
                (while (and (< attempt 2)
                            (or (= attempt 0) problem))
                  (cl-incf attempt)
                  (condition-case planning-error
                      (progn
                        (setq decision-plan
                              (llm-test--plan-decision-actions
                               (llm-test--planner-provider provider) group-setup
                               (if problem
                                   (format "%s\n\nCorrect the previous plan defect: %s\nPrevious draft: %S"
                                           (llm-test-spec-description test-spec)
                                           problem
                                           (list :instructions
                                                 (plist-get decision-plan :instructions)
                                                 :stages
                                                 (plist-get decision-plan :stages)))
                                 (llm-test-spec-description test-spec))
                               emacs-info (llm-test-spec-description test-spec)))
                        (setq problem
                              (llm-test--audit-action-plan
                               decision-provider group-setup
                               (llm-test-spec-description test-spec)
                               decision-plan)))
                    (error
                     (setq problem (error-message-string planning-error))
                     (llm-test--log "[Initial plan defect] %s" problem))))
                (when problem (error "Plan audit failed: %s" problem))))
            (setq final-result
                  (llm-test--run-decision-test
                   decision-provider emacs-info group-setup
                   (llm-test-spec-description test-spec) decision-plan)))
        (error
         (llm-test--log "[Action plan error] %s" (error-message-string err))
         (setq final-result (make-llm-test-result
                             :passed-p nil :reason (error-message-string err)))))
      (unless final-result
        (let ((state (read (llm-test--eval-in-emacs
                            emacs-info llm-test--frame-state-elisp))))
          (setf (llm-chat-prompt-interaction-content
                 (car (llm-chat-prompt-interactions prompt)))
                (format "%s\n\nPlanned instructions:\n%s\nCompleted action and judgment history:\n%s\nCurrent frame after decision-agent handoff:\n%s"
                        user-message (plist-get decision-plan :instructions)
                        (mapconcat #'identity llm-test--decision-history "\n")
                        state)))))
    (if final-result
        (setq done t)
      ;; The current llm development head still uses the legacy `incf'
      ;; macro when dispatching chat tool calls.
      (unless (fboundp 'incf)
        (require 'cl))
      (llm-test--run-test-async
       (llm-test--resolve-provider provider) prompt 1 suggestions
       (lambda (result)
         (setq final-result result
               done t))))
    (while (not done)
      ;; Process all events (user input, redisplay, timers, subprocess
      ;; I/O) so that Emacs remains responsive during the test.
      (sit-for 0.1))
    (setq llm-test--current-debug-file nil
          llm-test--start-time nil)
    final-result))

;;; Test Loading

(defun llm-test--slugify (string)
  "Convert STRING to a symbol-safe slug."
  (intern
   (replace-regexp-in-string
    "-+" "-"
    (replace-regexp-in-string
     "[^a-z0-9-]" "-"
     (downcase (string-trim string))))))

(defun llm-test-load-directory (directory)
  "Scan DIRECTORY for .yaml/.yml files and parse them all.
Returns a list of `llm-test-group' structs."
  (let ((files (append (directory-files directory t "\\.yaml\\'")
                       (directory-files directory t "\\.yml\\'"))))
    (mapcar #'llm-test--parse-yaml-file files)))

(cl-defun llm-test-register-tests (directory &key provider extra-load-path
                                             init-forms)
  "Register YAML test specs from DIRECTORY with ERT.
PROVIDER is the LLM provider to use; defaults to `llm-test-provider'
or the Elisp in `llm-test-provider-elisp-environment-variable'.

EXTRA-LOAD-PATH is a list of directories to add to the test subprocess
`load-path'.

INIT-FORMS is a list of elisp forms to evaluate in the subprocess at startup."
  (let ((groups (llm-test-load-directory directory)))
    (dolist (group groups)
      (let ((group-slug (llm-test--slugify (llm-test-group-name group)))
            (setup (llm-test-group-setup group)))
        (cl-loop for test in (llm-test-group-tests group)
                 for idx from 1
                 for test-name = (intern (format "llm-test/%s/%d" group-slug idx))
                 for description = (llm-test-spec-description test)
                 do (let ((the-test test)
                          (the-setup setup)
                          (the-provider provider)
                          (the-load-path extra-load-path)
                          (the-init-forms init-forms))
                      (ert-set-test
                       test-name
                       (make-ert-test
                        :name test-name
                        :expected-result-type (if (llm-test-spec-expected-failure the-test) :failed :passed)
                        :documentation (format "LLM test: %s (test %d)\n%s"
                                               (llm-test-group-name group)
                                               idx description)
                        :body (lambda ()
                                (let ((emacs-info (llm-test--start-emacs
                                                   :extra-load-path the-load-path
                                                   :init-forms the-init-forms)))
                                  (unwind-protect
                                      (let ((result (llm-test--run-test
                                                     the-provider emacs-info
                                                     the-setup the-test)))
                                        (llm-test--report-result result))
                                    (llm-test--stop-emacs emacs-info))))))))))))

(defun llm-test--report-result (result)
  "Report RESULT as an ERT pass or failure.
When `llm-test-warnings-as-errors' is non-nil, any suggestions
cause a failure even if the test passed."
  (let ((suggestions (llm-test-result-suggestions result)))
    (when suggestions
      (message "llm-test suggestions:\n%s"
               (mapconcat (lambda (s) (format "  - %s" s))
                          suggestions "\n")))
    (cond
     ((not (llm-test-result-passed-p result))
      (ert-fail (llm-test-result-reason result)))
     ((and llm-test-warnings-as-errors suggestions)
      (ert-fail
       (format "Test passed but had suggestions (warnings-as-errors):\n%s"
               (mapconcat (lambda (s) (format "  - %s" s))
                          suggestions "\n")))))))

(provide 'llm-test)
;;; llm-test.el ends here
