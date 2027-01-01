;;; llm-test.el --- LLM-driven testing for packages -*- lexical-binding: t -*-

;; Copyright (c) 2026  Andrew Hyatt <ahyatt@gmail.com>

;; Author: Andrew Hyatt <ahyatt@gmail.com>
;; Homepage: https://github.com/ahyatt/llm-test
;; Package-Requires: ((emacs "29.1") (llm "0.18.0") (yaml "0.5.0") (futur "1.2"))
;; Keywords: testing, tools
;; Version: 0.3.0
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
  "Provider used to run tests with a planned decision agent via `llm-decide'.
When nil, use the chat tool agent.  A decision provider can also be set
with `LLM_TEST_DECISION_PROVIDER_ELISP'."
  :type 'sexp
  :group 'llm-test)

(defcustom llm-test-planner-provider nil
  "Chat provider for planning decision actions.
When nil, use the regular test chat provider.  Command-line tests may set
`LLM_TEST_PLANNER_PROVIDER_ELISP' to a provider constructor expression."
  :type 'sexp
  :group 'llm-test)

(defcustom llm-test-decision-max-actions 40
  "Maximum decision actions per test before exhausting the action budget."
  :type 'integer
  :group 'llm-test)

(defcustom llm-test-planner-timeout 90
  "Timeout in seconds for synchronous planner, extension, and review calls."
  :type 'integer
  :group 'llm-test)

(defvar llm-test--decision-min-confidence 0.35
  "Minimum confidence for decision verdicts and prerequisite judgments.")

(defvar llm-test--evidence-threshold 0.7
  "Minimum Boolean confidence for assertion evidence and UI acceptance.")

(defvar llm-test--review-after-actions 12
  "Trigger a progress review after this many actions without progress.")

(defvar llm-test--history-snapshot-budget 8000
  "Character budget for past visual snapshots in decision context.")

(defvar llm-test--decision-max-extensions 2
  "Maximum chat catalog-extension requests during a decision test.")

(defvar llm-test--action-min-confidence 0.0
  "Minimum confidence for selecting an applicable decision action.")

(defvar llm-test--decision-max-reviews 2
  "Maximum chat progress-review requests during a decision test.")

(defvar llm-test--decision-max-waits 12
  "Maximum wait actions excluded from `llm-test-decision-max-actions'.")

(defvar llm-test--json-max-attempts 3
  "Maximum attempts for structured JSON planner calls before failing.")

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

(defvar-local llm-test--minibuffer-initial-input nil)

(defun llm-test--observe-minibuffer-setup ()
  (setq-local llm-test--minibuffer-initial-input
              (minibuffer-contents-no-properties)))
(add-hook 'minibuffer-setup-hook #'llm-test--observe-minibuffer-setup 90)

(defun llm-test--clear-minibuffer-initial-input ()
  (setq-local llm-test--minibuffer-initial-input nil))
(add-hook 'minibuffer-exit-hook #'llm-test--clear-minibuffer-initial-input)

(defun llm-test--paste-minibuffer-text (text)
  (unless (active-minibuffer-window)
    (error \"No active minibuffer\"))
  (with-current-buffer (window-buffer (active-minibuffer-window))
    (unless (eq (key-binding (vector 25)) 'yank)
      (error \"The current minibuffer does not provide the normal paste binding\"))
    (when (and (fboundp 'ido-active) (ido-active) (fboundp 'ido-tidy))
      (ido-tidy))
    (let* ((kill-ring (list text))
           (kill-ring-yank-pointer kill-ring)
           (interprogram-paste-function nil)
           (interprogram-cut-function nil))
      (execute-kbd-macro (vector 25)))
    (when (and (active-minibuffer-window)
               (bound-and-true-p icomplete-mode)
               (fboundp 'icomplete-exhibit))
      (icomplete-exhibit))))

(defun llm-test--type-buffer-text (text)
  (undo-boundary)
  (let ((before buffer-undo-list))
    (atomic-change-group (execute-kbd-macro text))
    (when (listp buffer-undo-list)
      (let (head (cur buffer-undo-list))
        (while (and cur (not (eq cur before)))
          (when (car cur) (push (car cur) head))
          (setq cur (cdr cur)))
        (setq buffer-undo-list (nconc (nreverse head) before))))
    (undo-boundary)))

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

(defun llm-test--window-bounds (w)
  (with-current-buffer (window-buffer w)
    (let* ((pmin (point-min))
           (pmax (point-max))
           (raw-start (window-start w))
           (start (min pmax (max pmin raw-start)))
           (raw-end (window-end w t))
           (end (if (and (<= pmin raw-start pmax) (<= start raw-end pmax))
                    raw-end
                  (save-excursion
                    (goto-char start)
                    (vertical-motion (max 1 (window-body-height w)) w)
                    (min pmax (max start (point)))))))
      (cons start end))))

(defun llm-test--window-lines (w)
  (with-current-buffer (window-buffer w)
    (save-excursion
      (let* ((bounds (llm-test--window-bounds w))
             (start (car bounds))
             (end (cdr bounds))
             (lines nil))
        (goto-char start)
        (while (< (point) end)
          (let ((line-start (point)))
            (vertical-motion 1 w)
            (let ((line-end (min end (point))))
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
        (nreverse lines)))))

(defun llm-test--window-point-state (w)
  (with-current-buffer (window-buffer w)
    (save-excursion
      (let* ((bounds (llm-test--window-bounds w))
             (start (car bounds))
             (end (cdr bounds)))
        (goto-char (window-point w))
        (list :point (point) :point-line (line-number-at-pos)
              :point-column (current-column)
              :point-line-text
              (when (<= start (point) end)
                (llm-test--window-contents-range
                 w (max start (line-beginning-position))
                 (min end (line-end-position)))))))))

(defun llm-test--window-highlights (w)
  (with-current-buffer (window-buffer w)
    (let* ((bounds (llm-test--window-bounds w))
           (bounds-start (car bounds))
           (bounds-end (cdr bounds)))
      (vconcat
       (cl-loop for overlay in (overlays-in bounds-start bounds-end)
                for face = (overlay-get overlay 'face)
                when (and face (not (overlay-get overlay 'invisible)))
                collect
                (let* ((start (max bounds-start (overlay-start overlay)))
                       (end (max start (min bounds-end (overlay-end overlay)))))
                  (list :start start :end end :face (format \"%s\" face)
                        :text (llm-test--window-contents-range w start end))))))))

(defun llm-test--window-display-transformed-p (w)
  (with-current-buffer (window-buffer w)
    (let* ((bounds (llm-test--window-bounds w))
           (start (car bounds))
           (end (cdr bounds)))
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
                                         (format-mode-line header-line-format nil w buf))))
                                (bounds (llm-test--window-bounds w)))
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
                                   :visible-start (car bounds)
                                   :visible-end (cdr bounds)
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
                    (when (and (or (integerp event) (symbolp event))
                               (symbolp command) (commandp command))
                      (let ((desc (key-description (vector event))))
                        (unless (string-match-p \"\\\\.\\\\.\" desc)
                          (puthash desc (symbol-name command) controls)))))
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
                               (let* ((input (minibuffer-contents-no-properties))
                                      (initial (or llm-test--minibuffer-initial-input \"\"))
                                      (is-default (and (not (string-empty-p initial))
                                                       (equal input initial))))
                                 (list :active t
                                       :prompt (or (minibuffer-prompt) \"\")
                                       :input input
                                       :initial-input initial
                                       :is-default (if is-default t json-false)
                                       :point-index
                                       (- (window-point mini-win)
                                          (minibuffer-prompt-end))
                                       :input-length (length input)
                                       :display
                                       (llm-test--window-contents-range
                                        mini-win (point-min) (point-max)))))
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
               (let ((truncated (llm-test--truncate-result raw-result)))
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
                            (format "%s\n\nFrame state:\n%s"
                                    truncated frame-state)))
                      (llm-test--log "[Frame State after %s]\n%s"
                                     name pretty-state)
                      (funcall callback result)
                      (futur-done nil)))
                  (lambda (err)
                    (llm-test--log "[Frame State FAILED for %s]: %S"
                                   name err)
                    (funcall callback truncated)
                    (futur-done nil)))))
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

(defconst llm-test--disallowed-command-regexp
  "\\`\\(?:\\(?:pp-\\)?eval-\\|ielm\\'\\|load-\\(?:file\\|library\\)\\'\\|\\(?:async-\\)?shell-command\\(?:-on-region\\)?\\'\\|eshell\\'\\|shell\\'\\|term\\'\\|ansi-term\\'\\|byte-compile-file\\'\\)"
  "Regexp matching non-UI evaluation, loading, and shell commands.")

(defun llm-test--user-command-p (name)
  "Return non-nil when NAME denotes an interactive user command."
  (and (stringp name)
       (string-match-p "\\`[^[:space:]()\"'`;,]+\\'" name)
       (not (string-match-p llm-test--disallowed-command-regexp name))))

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
                               (llm-test--type-buffer-text %S))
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
                (if (not (llm-test--user-command-p command))
                    (funcall callback
                             "ERROR: Lisp evaluation or shell commands are not allowed; supply programmatic setup in init-forms")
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
                     (futur-done nil)))))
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
                      :description "Explanation of why the test passed.")))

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
  \"selected-window\": {\"number\": <int or null>, \"buffer\": \"<buffer name>\"},
  \"windows\": [
    {
      \"number\": <int>,
      \"buffer\": \"<buffer name>\",
      \"mode\": \"<major mode>\",
      \"read-only\": true/null,
      \"minor-modes\": [\"<active minor mode>\", ...],
      \"point-min\": <int>, \"point-max\": <int>,
      \"visible-start\": <int>, \"visible-end\": <int>,
      \"display-transformed\": true/false,
      \"highlights\": [{\"face\": \"<face>\", \"text\": \"<text>\"}, ...],
      \"lines\": [\"<visual line 1>\", \"<visual line 2>\", ...],
      \"point\": <int>, \"point-line\": <int>, \"point-column\": <int>,
      \"point-line-text\": \"<text of line at point>\",
      \"header-line\": \"<header line text>\"  // only when present
    }
  ],
  \"input-request\": \"<single-key prompt>\" or null,
  \"selection-active\": true/false,
  \"selection-controls\": {\"<key>\": \"<command>\", ...},
  \"minibuffer\": {
    \"active\": true/false,
    \"prompt\": \"<prompt text>\",   // only when active
    \"input\": \"<input so far>\",   // only when active
    \"point-index\": <int>,           // only when active
    \"input-length\": <int>,          // only when active
    \"display\": \"<rendered text>\"  // only when active
  },
  \"isearch-active\": true/null,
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
  * Set a variable: run-command \"set-variable\" (it reads a Lisp expression, \
so enter string values quoted, e.g. \"\\\"foo\\\"\").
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

(cl-defstruct llm-test--action
  "One candidate user operation or assertion in a decision plan."
  kind value description optional context source binding buffer)

(defun llm-test--action-id (action)
  "Return the (KIND VALUE) identity pair for ACTION."
  (list (llm-test--action-kind action) (llm-test--action-value action)))

(defun llm-test--strip-json-fences (text)
  "Trim TEXT and remove any surrounding Markdown JSON code fences."
  (let ((trimmed (string-trim text)))
    (if (string-match
         "\\````\\(?:json\\)?[[:space:]]*\\(\\(?:.\\|\n\\)*?\\)[[:space:]]*```\\'"
         trimmed)
        (match-string 1 trimmed)
      trimmed)))

(defun llm-test--chat-text-sync (provider prompt label &optional timeout)
  "Call PROVIDER synchronously with PROMPT and return the raw text response.
LABEL names the operation in logs and error messages.
TIMEOUT defaults to `llm-test-planner-timeout'."
  (let ((llm-warn-on-nonfree nil)
        (effective-timeout (or timeout llm-test-planner-timeout))
        (response nil) (failure nil) (finished nil)
        (request nil))
    (setq request
          (llm-chat-async
           provider prompt
           (lambda (value) (setq response value finished t))
           (lambda (type message)
             (setq failure (format "%s: %s" type message)
                   finished t))))
    (let ((deadline (+ (float-time) effective-timeout)))
      (while (and (not finished) (< (float-time) deadline))
        (sit-for 0.1)))
    (unless finished
      (llm-cancel-request request)
      (error "%s timed out after %d seconds" label effective-timeout))
    (when failure
      (error "%s failed: %s" label failure))
    (unless (stringp response)
      (error "%s returned no text" label))
    (when (string-empty-p (string-trim response))
      (error "%s returned empty text" label))
    (llm-test--log "[%s response] %s" label response)
    response))

(defun llm-test--json-object-p (value)
  "Return non-nil when VALUE is a parsed JSON object alist."
  (and (proper-list-p value)
       (seq-every-p (lambda (entry)
                      (and (consp entry)
                           (let ((key (car entry)))
                             (or (stringp key) (and (symbolp key) key)))))
                    value)))

(defun llm-test--make-structured-prompt (provider content context schema)
  "Build a structured JSON chat prompt for PROVIDER.
CONTENT is the user prompt, CONTEXT is the system context, and SCHEMA is the
JSON response format.  Omits `:temperature' for providers advertising the
`reasoning' capability, since reasoning models often reject temperature."
  (apply #'llm-make-chat-prompt
         content
         :context context
         :response-format schema
         (unless (memq 'reasoning (llm-capabilities provider))
           (list :temperature 0))))

(defun llm-test--chat-json-with-retry
    (provider prompt label validator &optional max-attempts timeout)
  "Call PROVIDER with PROMPT, parse JSON, and validate with VALIDATOR.
LABEL names the operation in logs and errors.
Retries up to MAX-ATTEMPTS (default `llm-test--json-max-attempts') in the
same multi-turn PROMPT, keeping the assistant's previous output and appending
the exact rejection reason as a follow-up user turn so retries have full
context.  Transport errors and timeouts retry at most once without mutating
PROMPT.  TIMEOUT defaults to `llm-test-planner-timeout'."
  (let ((limit (or max-attempts llm-test--json-max-attempts))
        (attempt 0)
        (transport-failures 0)
        (result nil)
        (done nil))
    (while (not done)
      (cl-incf attempt)
      (let ((response nil))
        (condition-case transport-err
            (setq response
                  (llm-test--chat-text-sync provider prompt label timeout))
          (error
           (cl-incf transport-failures)
           (llm-test--log "[%s transport error (attempt %d/%d)] %s"
                          label attempt limit
                          (error-message-string transport-err))
           (when (or (>= attempt limit) (> transport-failures 1))
             (signal (car transport-err) (cdr transport-err)))))
        (when response
          (let ((last (car (last (llm-chat-prompt-interactions prompt)))))
            (unless (and last
                         (eq (llm-chat-prompt-interaction-role last)
                             'assistant))
              (llm-chat-prompt-append-response prompt response 'assistant)))
          (condition-case validation-err
              (let ((object (json-parse-string
                             (llm-test--strip-json-fences response)
                             :object-type 'alist
                             :array-type 'list
                             :false-object nil
                             :null-object nil)))
                (unless (llm-test--json-object-p object)
                  (error "Expected a top-level JSON object matching the schema, not an array or scalar"))
                (setq result (funcall validator object)
                      done t))
            (error
             (let ((msg (error-message-string validation-err)))
               (llm-test--log "[%s defect (attempt %d/%d)] %s"
                              label attempt limit msg)
               (if (< attempt limit)
                   (llm-chat-prompt-append-response
                    prompt
                    (format "Your previous response was rejected: %s\n\nFix this defect while preserving all other valid requirements, and return a complete valid JSON response matching the required schema."
                            msg)
                    'user)
                 (signal (car validation-err) (cdr validation-err)))))))))
    result))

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

(defun llm-test--candidate-mode-names (text)
  "Return distinct `*-mode' identifier strings mentioned in TEXT."
  (let ((start 0) (names nil))
    (while (string-match "\\b[[:word:]-]+-mode\\b" text start)
      (let ((name (match-string 0 text)))
        (unless (member name names)
          (push name names)))
      (setq start (match-end 0)))
    (nreverse names)))

(defun llm-test--canonical-key (value)
  "Return canonical Emacs key notation for VALUE, including common key names."
  (key-description
   (kbd (pcase (downcase value)
          ((or "enter" "return") "RET")
          ("tab" "TAB") ("space" "SPC")
          ("escape" "ESC") ("backspace" "DEL")
          (_ value)))))

(defconst llm-test--help-stopwords
  '("the" "and" "for" "with" "from" "that" "this" "into" "onto" "have" "has"
    "are" "was" "were" "not" "all" "any" "can" "should" "must" "will" "then"
    "after" "before" "when" "where" "while" "until" "only" "also" "still"
    "using" "use" "used" "mode" "open" "save" "buffer" "file" "line" "lines"
    "text" "press" "type" "run" "verify" "check" "confirm" "ensure" "assert"
    "test" "wait" "appears" "appear" "visible" "shows" "show" "contains"
    "contain" "does" "without" "error" "errors" "current" "new")
  "Common English and test-specification words excluded from help ranking.")

(defun llm-test--help-words (text)
  "Return distinct informative words from TEXT for native help retrieval."
  (delete-dups
   (seq-filter (lambda (word) (> (length word) 2))
               (split-string (downcase text) "[^[:alnum:]]+" t))))

(defun llm-test--planning-reference (emacs-info setup test)
  "Read native command help for SETUP and TEST from EMACS-INFO.
Resolves mode symbols and command definitions inside the test subprocess
without enabling modes or changing test buffers."
  (when emacs-info
    (let* ((combined (concat setup "\n" test))
           (candidates (llm-test--candidate-mode-names combined))
           (tokens (delete-dups
                    (seq-filter
                     (lambda (tok)
                       (and (>= (length tok) 3)
                            (llm-test--user-command-p tok)
                            (not (member tok candidates))))
                     (split-string (downcase combined) "[^[:alnum:]-]+" t))))
           (disallowed llm-test--disallowed-command-regexp)
           (code
            `(let ((candidates ',candidates)
                   (tokens ',tokens)
                   (disallowed ,disallowed)
                   modes explicit-maps speculative-maps prefixes seen-maps
                   commands keys disallowed-keys docs details)
               (dolist (name candidates)
                 (let ((sym (intern name)))
                   (when (and (fboundp sym) (autoloadp (symbol-function sym)))
                     (ignore-errors (autoload-do-load (symbol-function sym) sym)))
                   (when (and (commandp sym)
                              (not (string-match-p disallowed name)))
                     (push sym modes)
                     (push name commands)
                     (push (format "%s: %s" sym
                                   (truncate-string-to-width
                                    (or (documentation sym) "") 1200))
                           docs)
                     (when (string-match-p "-" name)
                       (let ((pfx (car (split-string name "-"))))
                         (when (>= (length pfx) 2)
                           (push pfx prefixes)))))))
               ;; Resolve autoloaded and already-loaded commands named in the spec
               ;; so their subcommands, docstrings, and mode maps are visible.
               (dolist (name tokens)
                 (let ((sym (intern-soft name)))
                   (when (and sym (fboundp sym)
                              (not (string-match-p disallowed name)))
                     (let ((was-autoload (autoloadp (symbol-function sym))))
                       (when was-autoload
                         (ignore-errors
                           (autoload-do-load (symbol-function sym) sym)))
                       (when (and (commandp sym)
                                  (or was-autoload (string-match-p "-" name)))
                         (push name commands)
                         (push (format "%s: %s" sym
                                       (truncate-string-to-width
                                        (or (documentation sym) "") 1200))
                               docs)
                         (dolist (suffix '("-mode-map" "-map"))
                           (let ((map-sym (intern-soft (concat name suffix))))
                             (when (and map-sym (boundp map-sym)
                                        (keymapp (symbol-value map-sym)))
                               (push (symbol-value map-sym) explicit-maps))))
                         (if (string-match-p "-" name)
                             (let ((pfx (car (split-string name "-"))))
                               (when (>= (length pfx) 2)
                                 (push pfx prefixes)))
                           (let ((map-sym (intern-soft (concat name "-mode-map"))))
                             (when (and map-sym (boundp map-sym)
                                        (keymapp (symbol-value map-sym)))
                               (push name prefixes)))))))))
               ;; Scan loaded *-mode-map keymaps matching referenced command/mode prefixes
               ;; (e.g. :interactive nil minor modes like ekg-capture-mode-map).
               (setq prefixes (delete-dups prefixes))
               (when prefixes
                 (let ((prefix-re (concat "\\`" (regexp-opt prefixes)
                                          "\\(?:-.*\\)?-mode-map\\'")))
                   (mapatoms
                    (lambda (sym)
                      (let ((sname (symbol-name sym)))
                        (when (and (boundp sym)
                                   (string-match-p prefix-re sname)
                                   (not (string-match-p disallowed sname))
                                   (keymapp (symbol-value sym)))
                          (push (symbol-value sym) speculative-maps)))))))
               ;; Include active non-global maps from the initial selected buffer.
               (with-current-buffer (window-buffer (selected-window))
                 (dolist (m (current-active-maps))
                   (unless (eq m (current-global-map))
                     (push m speculative-maps))))
               (setq modes (nreverse modes))
               (dolist (map-spec
                        (append
                         (list (cons (current-global-map) 'global))
                         (delq nil
                               (mapcar
                                (lambda (mode)
                                  (let ((sym (intern (concat (symbol-name mode)
                                                             "-map"))))
                                    (when (boundp sym)
                                      (cons (symbol-value sym) 'explicit))))
                                modes))
                         (mapcar (lambda (m) (cons m 'explicit)) explicit-maps)
                         (mapcar (lambda (m) (cons m 'speculative)) speculative-maps)))
                 (let ((map (car map-spec))
                       (origin (cdr map-spec)))
                   (when (and (keymapp map) (not (memq map seen-maps)))
                     (push map seen-maps)
                     (let ((map-doc-count 0))
                       (dolist (entry (accessible-keymaps map))
                         (map-keymap
                          (lambda (event binding)
                            (when (and (or (integerp event) (symbolp event))
                                       (symbolp binding) (commandp binding))
                              (let ((key (key-description
                                          (vconcat (car entry) (vector event)))))
                                (unless (string-match-p
                                         "mouse\\|wheel\\|drag\\|menu\\|tool-bar" key)
                                  (if (string-match-p disallowed
                                                      (symbol-name binding))
                                      (push key disallowed-keys)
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
                                                        (or (documentation (intern name)) "")
                                                        600))
                                               related))))
                                        (push (cons binding
                                                    (concat doc "\nReferenced help:\n"
                                                            (mapconcat #'identity
                                                                       related "\n")))
                                              details)))
                                    (when (and (not (eq origin 'global))
                                               (not (string-prefix-p "<remap>" key))
                                               (not (memq binding '(self-insert-command
                                                                    digit-argument
                                                                    negative-argument
                                                                    undefined ignore)))
                                               (or (eq origin 'explicit)
                                                   (< map-doc-count 60)))
                                      (setq map-doc-count (1+ map-doc-count))
                                      (push (format "%s -> %s: %s" key binding
                                                    (car (split-string
                                                          (or (documentation binding) "")
                                                          "\n")))
                                            docs)))))))
                          (cdr entry)))))))
               (mapatoms (lambda (symbol)
                           (when (commandp symbol)
                             (push (symbol-name symbol) commands))))
               (list :modes modes
                     :commands (delete-dups commands)
                     :keys (delete-dups
                            (append keys
                                    (cl-loop for code from 32 to 126
                                             collect
                                             (key-description (vector code)))))
                     :disallowed-keys (delete-dups disallowed-keys)
                     :details details
                     :docs (mapconcat #'identity (delete-dups docs) "\n")))))
      (let* ((reference (read (llm-test--eval-in-emacs
                               emacs-info (prin1-to-string code))))
             (modes (plist-get reference :modes)))
        (setf (plist-get reference :commands)
              (seq-filter #'llm-test--user-command-p
                          (plist-get reference :commands)))
        (setf (plist-get reference :disallowed-keys)
              (seq-difference (plist-get reference :disallowed-keys)
                              (plist-get reference :keys)))
        (setf (plist-get reference :details)
              (seq-filter (lambda (entry)
                            (llm-test--user-command-p (symbol-name (car entry))))
                          (plist-get reference :details)))
        (let* ((query (llm-test--help-words (concat setup " " test)))
               (ignored (append llm-test--help-stopwords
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
                                                   query (llm-test--help-words first))))))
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
          reference)))))

(defun llm-test--spec-source-lines (setup test)
  "Return stable source IDs paired with nonempty lines of SETUP and TEST."
  (cl-loop for (prefix . text) in (list (cons "setup" setup) (cons "test" test))
           append (cl-loop for line in (split-string text "\n") for i from 1
                           unless (string-empty-p (string-trim line))
                           collect (cons (format "%s-%d" prefix i)
                                         (string-trim line)))))

(defun llm-test--parse-action-item (item)
  "Validate one JSON action alist ITEM and return an `llm-test--action'."
  (unless (llm-test--json-object-p item)
    (error "Action item must be a JSON object: %S" item))
  (let* ((kind (alist-get "kind" item nil nil #'string=))
         (value (alist-get "value" item nil nil #'string=))
         (description (alist-get "description" item nil nil #'string=))
         (optional (alist-get "optional" item nil nil #'string=))
         (context (alist-get "context" item nil nil #'string=)))
    (unless (memq optional '(nil t))
      (error "Action optional must be a boolean: %S" item))
    (when (equal kind "input")
      (pcase context
        ("buffer" (setq kind "buffer-input"))
        ("minibuffer" (setq kind "minibuffer-input"))
        (_ (error "Input requires a buffer or minibuffer context: %S" item))))
    (unless (and (member kind '("command" "key" "buffer-input" "minibuffer-input"
                                "request-input" "wait"))
                 (stringp value)
                 (stringp description) (< 0 (length description) 501))
      (error "Invalid planned action: %S" item))
    (pcase kind
      ("command"
       (unless (and (< 0 (length value) 4001) (llm-test--user-command-p value))
         (error "Invalid or disallowed command: %S" value))
       (setq value (intern value) context "buffer"))
      ("buffer-input"
       (unless (< 0 (length value) 4001)
         (error "Buffer input length out of range"))
       (setq context "buffer"))
      ("minibuffer-input"
       ;; Minibuffer replies are single-line data confirmed separately with RET;
       ;; trailing newlines pasted into a minibuffer corrupt completion/parsing.
       (setq value (replace-regexp-in-string "[\r\n]+\\'" "" value))
       (when (or (string-empty-p value) (> (length value) 4000))
         (error "Minibuffer input must contain non-newline text; use key RET to confirm"))
       (setq context "minibuffer"))
      ("key"
       (unless (and (< 0 (length value) 4001)
                    (condition-case nil (kbd value) (error nil)))
         (error "Invalid key notation: %S" value))
       (setq value (llm-test--canonical-key value))
       (unless (member context '(nil "buffer" "minibuffer" "key-prompt"))
         (error "Invalid key context: %S" context))
       (setq context (or context "buffer")))
      ("request-input"
       (unless (< 0 (length value) 4001)
         (error "Request-input description length out of range"))
       (unless (member context '(nil "buffer" "minibuffer" "key-prompt"))
         (error "Invalid request-input context: %S" context))
       (setq context (or context "buffer")))
      ("wait"
       (let* ((trimmed (string-trim value))
              (parsed (when (string-match-p
                             "\\`[0-9]+\\(?:\\.[0-9]+\\)?\\(?:[[:space:]]*s\\(?:ecs?\\|econds?\\)?\\)?\\'"
                             trimmed)
                        (string-to-number trimmed)))
              (secs (if (and parsed (> parsed 0))
                        (min 30 (max 1 parsed))
                      3)))
         (setq value secs context "buffer"))))
    (make-llm-test--action :kind (intern kind)
                           :value value
                           :description description
                           :optional optional
                           :context context)))

(defun llm-test--parse-stage-plan (object)
  "Validate parsed stage-plan alist OBJECT into an internal plan plist."
  (unless (llm-test--json-object-p object)
    (error "Plan must be a JSON object"))
  (let ((instructions (alist-get "instructions" object nil nil #'string=))
        (stages (alist-get "stages" object nil nil #'string=))
        (total 0) parsed)
    (unless (and (stringp instructions) (< 0 (length instructions) 8001)
                 (listp stages) (< 0 (length stages) 13))
      (error "Plan requires instructions and 1 to 12 stages"))
    (dolist (stage stages)
      (unless (llm-test--json-object-p stage)
        (error "Stage must be a JSON object: %S" stage))
      (let* ((goal (alist-get "goal" stage nil nil #'string=))
             (items (alist-get "actions" stage nil nil #'string=))
             (checks (alist-get "checks" stage nil nil #'string=))
             (reqs (alist-get "requirements" stage nil nil #'string=))
             (_ (unless (listp items)
                  (error "Stage actions must be a list")))
             (_ (unless (and (listp checks) (<= (length checks) 12))
                  (error "Stage checks must be a list of at most 12 items")))
             (actions (mapcar #'llm-test--parse-action-item items))
             (verify-actions
              (mapcar
               (lambda (check)
                 (unless (or (stringp check) (llm-test--json-object-p check))
                   (error "Invalid milestone check: %S" check))
                 (let ((text (if (stringp check) check
                               (alist-get "text" check nil nil #'string=)))
                       (source (and (listp check)
                                    (alist-get "source" check nil nil #'string=))))
                   (unless (and (stringp text) (< 0 (length text) 1001)
                                (or (stringp check)
                                    (and (listp source) (< 0 (length source) 13)
                                         (seq-every-p #'stringp source))))
                     (error "Invalid milestone check: %S" check))
                   (make-llm-test--action :kind 'verify
                                          :value text
                                          :description "Milestone assertion"
                                          :optional nil
                                          :source source)))
               checks))
             (all-actions (append actions verify-actions))
             (parsed-reqs nil))
        (unless (and (stringp goal) (< 0 (length goal) 1001))
          (error "Stage requires an observable goal"))
        (cl-incf total (length all-actions))
        (when (> total 60)
          (error "Plan exceeds 60 actions and checks"))
        (when reqs
          (unless (and (listp reqs) (<= (length reqs) 12))
            (error "Stage requirements must be a list of at most 12 items"))
          (setq parsed-reqs
                (mapcar
                 (lambda (req)
                   (unless (llm-test--json-object-p req)
                     (error "Invalid requirement contract: %S" req))
                   (let ((kind (alist-get "kind" req nil nil #'string=))
                         (value (alist-get "value" req nil nil #'string=))
                         (source (alist-get "source" req nil nil #'string=)))
                     (unless (and (member kind '("command" "key"))
                                  (stringp value) (< 0 (length value) 201)
                                  (listp source) (< 0 (length source) 13)
                                  (seq-every-p #'stringp source))
                       (error "Invalid requirement contract: %S" req))
                     (when (and (equal kind "command")
                                (not (llm-test--user-command-p value)))
                       (error "Requirement command must be a valid user command: %s"
                              value))
                     (list (intern kind)
                           (if (equal kind "key")
                               (llm-test--canonical-key value) value)
                           source)))
                 reqs)))
        (when (or all-actions parsed-reqs)
          (push (list :goal goal :actions all-actions :requirements parsed-reqs)
                parsed))))
    (unless parsed
      (error "Plan requires at least one non-empty stage with actions, checks, or requirements"))
    (unless (seq-some (lambda (stage)
                        (seq-some (lambda (a)
                                    (eq (llm-test--action-kind a) 'verify))
                                  (plist-get stage :actions)))
                      parsed)
      (error "Plan must contain at least one verification check: at least one stage must include a non-empty checks array citing the test's source line IDs"))
    (list :instructions instructions :stages (nreverse parsed))))

(defun llm-test--parse-action-plan (response)
  "Validate JSON string RESPONSE as an ordered stage plan."
  (llm-test--parse-stage-plan
   (json-parse-string (llm-test--strip-json-fences response)
                      :object-type 'alist
                      :array-type 'list
                      :false-object nil
                      :null-object nil)))

(defun llm-test--plan-schema (sources)
  "Build the JSON schema for action planning using source IDs from SOURCES."
  (let ((source-enum (vconcat (mapcar #'car sources))))
    `(:type "object"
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
                                                                            :enum ["command" "key" "buffer-input" "minibuffer-input"
                                                                                   "request-input" "wait"])
                                                                     :value (:type "string")
                                                                     :description (:type "string")
                                                                     :optional (:type "boolean")
                                                                     :context (:type "string"
                                                                                     :enum ["buffer" "minibuffer" "key-prompt"]))
                                                              :required ["kind" "value" "description" "optional" "context"]
                                                              :additionalProperties :false))
                                                :checks
                                                (:type "array"
                                                       :items
                                                       (:type "object"
                                                              :properties
                                                              (:text (:type "string")
                                                                     :source (:type "array"
                                                                                    :items (:type "string" :enum ,source-enum)))
                                                              :required ["text" "source"]
                                                              :additionalProperties :false))
                                                :requirements
                                                (:type "array"
                                                       :items
                                                       (:type "object"
                                                              :properties
                                                              (:kind (:type "string" :enum ["command" "key"])
                                                                     :value (:type "string")
                                                                     :source (:type "array"
                                                                                    :items (:type "string" :enum ,source-enum)))
                                                              :required ["kind" "value" "source"]
                                                              :additionalProperties :false)))
                                         :required ["goal" "actions" "checks" "requirements"]
                                         :additionalProperties :false)))
            :required ["instructions" "stages"]
            :additionalProperties :false)))

(defconst llm-test--planning-instructions
  "Plan an Emacs UI test as ordered goal stages with suggested user actions.
Return JSON with instructions and stages (1-12 stages, <=60 total actions+checks).
Each stage has: goal, actions, checks, and requirements.

Original specification rules:
- Preserve every setup requirement, explicit ordering dependency, literal text,
  and requested assertion, including deliberately false assertions.
- checks: ONLY assertions explicitly requested in the original test, each with
  text and source line IDs. Closely preserve the original assertion wording—NEVER
  invent extra requirements, stricter bounds, or specific items (e.g. candidate
  names or exact counts) not stated in the original test. Use checks=[] for
  setup or work-only stages,
  and ensure at least one stage has a non-empty checks array.
  Preserve temporal scope: put checks of transient states in their own stage
  before later mutations, and keep work for a final check in one stage.
- requirements: ONLY interactive commands or key bindings explicitly named
  verbatim in the original specification (with source line IDs). Leave empty
  for ordinary-language operations whose method is flexible.
- Do not emit an empty stage (actions=[], checks=[], requirements=[]); if
  setup only describes pre-initialized state (such as from :init-forms),
  skip straight to the first stage with actions or checks.

Action suggestions (alternatives, not a fixed script):
- command: interactive Emacs command name (no arguments, context=buffer).
  Include every required setup mode and interactive command in actions.
- buffer-input: exact literal text for a buffer (context=buffer). For multi-line
  literal text, prefer one buffer-input with literal \\n between lines rather
  than splitting with RET.
- minibuffer-input: exact literal reply to a prompt (context=minibuffer, no
  trailing newline). Pair prompting commands with separate minibuffer-input
  and key RET actions.
- key: one Emacs kbd binding. Use context=minibuffer for prompt keys (e.g. RET,
  TAB), context=key-prompt for single-key echo-area prompts, and context=buffer
  otherwise.
- request-input: declare a value only discoverable at runtime (never invent a
  placeholder literal).
- wait: ONLY for real asynchronous operations (subprocesses, network calls),
  never for synchronous editing or verification.

Emacs conventions:
- When opening a new buffer with switch-to-buffer, supply a buffer name
  minibuffer-input before RET; if the current buffer is already writable and no
  separate buffer is requested, configure it directly.
- To set a variable interactively, use command set-variable (replying with the
  variable name + RET, then the Lisp-syntax value—double-quoted for strings—
  + RET) in the same stage as the edit that exercises it.
- delete-selection-mode is off by default in Emacs: to replace existing
  buffer text after marking a region (such as C-x h), delete the region
  first (DEL, C-w, or delete-region) before sending buffer-input.
- Use native help to check actual command behavior and prompt formats. Never
  generate eval, file-loading, or shell commands."
  "Concise, general planning guidance for Emacs decision tests.")

(defun llm-test--mandatory-operation-p (requirement setup test)
  "Return non-nil when REQUIREMENT is named verbatim in SETUP or TEST.
Validates REQUIREMENT's cited source line IDs against SETUP and TEST."
  (and (memq (car requirement) '(command key))
       (let* ((kind (car requirement))
              (value (cadr requirement))
              (ids (nth 2 requirement))
              (lines (llm-test--spec-source-lines setup test))
              (valid-ids (and (listp ids) ids (<= (length ids) 12)
                              (seq-every-p (lambda (id) (assoc id lines)) ids)))
              (source (and valid-ids
                           (mapconcat (lambda (id) (or (cdr (assoc id lines)) ""))
                                      ids " ")))
              (names (if (eq kind 'key)
                         (pcase value
                           ("RET" '("RET" "Return" "Enter" "C-m"))
                           ("TAB" '("TAB" "Tab" "C-i"))
                           ("SPC" '("SPC" "Space"))
                           ("ESC" '("ESC" "Escape"))
                           ("DEL" '("DEL" "Backspace"))
                           (_ (list value)))
                       (list value)))
              (case-fold-search nil))
         (and source
              (seq-some
               (lambda (name)
                 (string-match-p
                  (concat "\\(?:\\`\\|[^[:alnum:]-]\\)"
                          (regexp-quote name)
                          "\\(?:\\'\\|[^[:alnum:]-]\\)")
                  source))
               names)))))

(defun llm-test--operation-before-check-p (requirement check)
  "Return non-nil when REQUIREMENT precedes CHECK in original source order."
  (let* ((test-lines (seq-filter (lambda (id) (string-prefix-p "test-" id))
                                 (and check (llm-test--action-source check))))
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
  "Return SETUP and TEST text up through the source lines cited by CHECK."
  (let* ((ids (seq-filter (lambda (id) (string-prefix-p "test-" id))
                          (and check (llm-test--action-source check))))
         (limit (and ids
                     (apply #'max (mapcar
                                   (lambda (id) (string-to-number (substring id 5)))
                                   ids)))))
    (concat "Original setup:\n" setup
            "\nOriginal test through this assertion:\n"
            (if limit
                (mapconcat #'identity (seq-take (split-string test "\n") limit) "\n")
              test))))

(defun llm-test--plan-decision-actions
    (provider setup test &optional emacs-info audit-provider)
  "Ask PROVIDER for an ordered stage plan covering SETUP and TEST.
EMACS-INFO supplies native command help and subprocess validation inventories.
When AUDIT-PROVIDER is non-nil, audit each candidate plan with it and retry
in the same conversation with exact defect feedback."
  (unless (memq 'json-response (llm-capabilities provider))
    (error "Planner provider does not advertise JSON schema support"))
  (let* ((reference (llm-test--planning-reference emacs-info setup test))
         (sources (llm-test--spec-source-lines setup test))
         (source-ids (mapcar #'car sources))
         (schema (llm-test--plan-schema sources))
         (setup-candidates (llm-test--candidate-mode-names setup))
         (setup-modes
          (if reference
              (seq-filter (lambda (m) (member (symbol-name m) setup-candidates))
                          (plist-get reference :modes))
            (mapcar #'intern setup-candidates)))
         (prompt
          (llm-test--make-structured-prompt
           provider
           (format "Setup:\n%s\n\nTest:\n%s\n\nOriginal source line IDs:\n%s\n\nNative mode commands and documentation:\n%s"
                   setup test
                   (mapconcat (lambda (entry) (format "%s: %s" (car entry) (cdr entry)))
                              sources "\n")
                   (or (plist-get reference :docs) ""))
           llm-test--planning-instructions
           schema))
         (plan
          (llm-test--chat-json-with-retry
           provider prompt "Planner"
           (lambda (object)
             (let ((candidate (llm-test--parse-stage-plan object)))
               ;; Drop invalid initial route proposals rather than rejecting faithful goals.
               (when reference
                 (let ((known-keys (plist-get reference :keys))
                       (disallowed-keys (plist-get reference :disallowed-keys))
                       (known-cmds (plist-get reference :commands))
                       (verbatim-req-keys
                        (cl-loop for stage in (plist-get candidate :stages)
                                 append (cl-loop for req in (plist-get stage :requirements)
                                                 when (and (eq (car req) 'key)
                                                           (not (member (cadr req)
                                                                        (plist-get reference :disallowed-keys)))
                                                           (llm-test--mandatory-operation-p
                                                            req setup test))
                                                 collect (cadr req)))))
                   (dolist (stage (plist-get candidate :stages))
                     (setf (plist-get stage :actions)
                           (seq-filter
                            (lambda (action)
                              (let ((valid
                                     (pcase (llm-test--action-kind action)
                                       ('key
                                        (or (and (equal (llm-test--action-context action) "key-prompt")
                                                 (= (length (kbd (llm-test--action-value action))) 1))
                                            (and (not (member (llm-test--action-value action)
                                                              disallowed-keys))
                                                 (or (member (llm-test--action-value action) known-keys)
                                                     (member (llm-test--action-value action)
                                                             verbatim-req-keys)))))
                                       ('command
                                        (member (symbol-name (llm-test--action-value action))
                                                known-cmds))
                                       (_ t))))
                                (unless valid
                                  (llm-test--log "[Rejected initial route] %S" action))
                                valid))
                            (plist-get stage :actions))))))
               ;; Validate source citations and requirement symbols.
               (dolist (stage (plist-get candidate :stages))
                 (dolist (action (plist-get stage :actions))
                   (when (and (eq (llm-test--action-kind action) 'verify)
                              (llm-test--action-source action))
                     (when-let* ((bad-ids
                                  (seq-filter (lambda (id) (not (assoc id sources)))
                                              (llm-test--action-source action))))
                       (error "Assertion %S cites unknown source line ID(s) %S; valid IDs are %S"
                              (llm-test--action-value action) bad-ids source-ids))))
                 (dolist (req (plist-get stage :requirements))
                   (when-let* ((bad-ids
                                (seq-filter (lambda (id) (not (assoc id sources)))
                                            (nth 2 req))))
                     (error "Requirement %S cites unknown source line ID(s) %S; valid IDs are %S"
                            req bad-ids source-ids))
                   (when reference
                     (pcase (car req)
                       ('command
                        (unless (member (cadr req) (plist-get reference :commands))
                          (error "Requirement command absent from native commands: %s" (cadr req))))
                       ('key
                        (when (member (cadr req) (plist-get reference :disallowed-keys))
                          (error "Requirement key is bound to a disallowed command: %s" (cadr req)))
                        (unless (or (member (cadr req) (plist-get reference :keys))
                                    (llm-test--mandatory-operation-p req setup test))
                          (error "Requirement key absent from native bindings: %s" (cadr req))))))))
               ;; Verify every setup mode resolved in the subprocess appears in the plan.
               (let ((all-actions (cl-loop for stage in (plist-get candidate :stages)
                                           append (plist-get stage :actions))))
                 (dolist (mode setup-modes)
                   (unless (seq-some
                            (lambda (action)
                              (and (memq (llm-test--action-kind action)
                                         '(command minibuffer-input verify))
                                   (string-match-p
                                    (regexp-opt (list (symbol-name mode)) 'symbols)
                                    (format "%s" (llm-test--action-value action)))))
                            all-actions)
                     (error "Plan omits setup mode %s; include its command action in setup (keeping checks=[] for setup-only stages)"
                            mode))))
               (when reference
                 (setf (plist-get candidate :reference) reference)
                 (setf (plist-get candidate :native-help) (plist-get reference :docs)))
               (when audit-provider
                 (when-let* ((problem (llm-test--audit-action-plan
                                       audit-provider setup test candidate)))
                   (error "Plan audit failed: %s" problem)))
               candidate)))))
    (llm-test--log "[Plan instructions] %s" (plist-get plan :instructions))
    (llm-test--log "[Action plan] %S" plan)
    plan))

(defun llm-test--audit-action-plan (provider setup test plan)
  "Use PROVIDER to check PLAN for defects against SETUP and TEST."
  (let* ((print-escape-newlines t)
         (procedure (list :instructions (plist-get plan :instructions)
                          :stages (plist-get plan :stages)))
         (context (format "Original setup:\n%s\nOriginal test:\n%s\nProposed procedure:\n%S\nNative command help:\n%s"
                          setup test procedure (or (plist-get plan :native-help) "")))
         (answers
          (llm-decide
           provider
           (list
            (make-llm-question-bool
             :name 'constraints
             :instructions "Does the plan preserve all original assertions (including false ones) and literal input constraints?"
             :true-description "Original assertions and literal constraints are preserved."
             :false-description "An original assertion or literal constraint is altered or dropped.")
            (make-llm-question-bool
             :name 'coverage
             :instructions "Do the ordered stages cover all requested setup, operations, and assertions? Runtime-only inputs may use request-input."
             :true-description "Every required part is covered."
             :false-description "A required setup step, operation, or assertion is missing.")
            (make-llm-question-bool
             :name 'ordering
             :instructions "Does the stage order preserve every explicit then/before/after dependency?"
             :true-description "All explicit ordering dependencies are respected."
             :false-description "An explicit ordering dependency is reversed.")
            (make-llm-question-bool
             :name 'behavior
             :instructions "Are the requested operations compatible with Emacs native behavior? Minor route guesses are recoverable; reject direct contradictions or unsafe operations."
             :true-description "Operations agree with native Emacs behavior."
             :false-description "An operation directly contradicts native help or is unsafe."))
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
                   "constraints: Preserve every original assertion and literal constraint exactly")
                  ('coverage
                   "coverage: Include every required setup step, operation, prompt confirmation, and assertion")
                  ('ordering
                   "ordering: Preserve every explicit then/before/after dependency")
                  (_ "behavior: Correct command behavior or input format using native help"))
                problems))))
    (when problems (mapconcat #'identity problems "; "))))

(defun llm-test--decision-act (emacs-info action)
  "Execute `llm-test--action' ACTION in EMACS-INFO and return a status string."
  (let ((kind (llm-test--action-kind action))
        (value (llm-test--action-value action)))
    (pcase kind
      ('wait
       (let ((secs (if (and (numberp value) (> value 0))
                       (min 30 (max 1 value))
                     3)))
         (sit-for secs)
         (format "Waited %s seconds; observe the UI again" secs)))
      ('focus-window
       (let ((target-buf (llm-test--action-buffer action)))
         (unless (and (integerp value) (>= value 0) (stringp target-buf))
           (error "Invalid visible window target"))
         (llm-test--eval-in-emacs
          emacs-info
          (format
           "(let* ((wins (seq-remove
                          (lambda (w) (string= (buffer-name (window-buffer w)) \"*Warnings*\"))
                          (window-list nil 'no-minibuf)))
                   (window (nth %d wins)))
              (unless (and (window-live-p window)
                           (equal (buffer-name (window-buffer window)) %S))
                (error \"Visible window target changed; observe again\"))
              (select-window window)
              (buffer-name (window-buffer window)))"
           value target-buf))))
      ('key
       (llm-test--eval-in-emacs
        emacs-info
        (if (equal (llm-test--action-context action) "key-prompt")
            (format "(progn (setq unread-command-events
                                  (append unread-command-events
                                          (listify-key-sequence (kbd %S))))
                            \"Keys queued\")"
                    value)
          (format "(let* ((buf (window-buffer (or (active-minibuffer-window)
                                                  (selected-window))))
                          (binding (with-current-buffer buf
                                     (key-binding (kbd %S) t))))
                     (when (and (symbolp binding) binding
                                (string-match-p %S (symbol-name binding)))
                       (error \"Key %%s is bound to disallowed command %%s\"
                              %S binding))
                     (setq unread-command-events
                           (append unread-command-events
                                   (listify-key-sequence (kbd %S))))
                     \"Keys queued\")"
                  value llm-test--disallowed-command-regexp value value))))
      ('command
       (llm-test--eval-in-emacs
        emacs-info
        (format "(progn (run-at-time 0 nil (lambda ()
                          (with-current-buffer (window-buffer (selected-window))
                            (call-interactively '%s))))
                        \"Command scheduled\")"
                value)))
      ('buffer-input
       (llm-test--eval-in-emacs
        emacs-info
        (format "(if (active-minibuffer-window)
                     (error \"Wrong input context\")
                   (with-current-buffer (window-buffer (selected-window))
                     (llm-test--type-buffer-text %S))
                   \"Text entered\")"
                value)))
      ('minibuffer-input
       (llm-test--eval-in-emacs
        emacs-info
        (format "(if (active-minibuffer-window)
                     (progn (llm-test--paste-minibuffer-text %S) \"Text entered\")
                   (error \"Wrong input context\"))"
                value)))
      (_ (error "Unsupported action kind: %S" kind)))))

(defvar llm-test--decision-history nil
  "Ordered action and observation log from the latest decision run.")

(defconst llm-test--decision-observation-guide
  "Frame guide: windows[].lines are visible display lines (a trailing \\n is a
hard newline; entries without \\n are visual wraps). point, point-line (1-based),
point-column, and point-line-text show the cursor. When visible-start/end match
point-min/max and display-transformed is false, all buffer text is visible; when
display-transformed is true, overlays or folding may hide text. highlights lists
visible overlay faces/text. minibuffer reports prompt, input, initial-input,
is-default (true when input matches the command's pre-populated default),
point-index, input-length, and rendered display; typing inserts at point-index
(C-a then C-k
clears input). input-request is a single-key echo-area prompt. selection-active
and selection-controls report an active overriding selection keymap. Older
history frames do not describe the current UI."
  "Concise guide to the JSON frame state for decision queries.")

(defun llm-test--decision-frame (emacs-info)
  "Return the current JSON frame string from EMACS-INFO.
When the child Emacs reports a short `pending-display' delay (such
as `icomplete-compute-delay' under `fido-mode'), wait once for the
delayed display update to settle and re-read the frame."
  (let ((state (read (llm-test--eval-in-emacs
                      emacs-info llm-test--frame-state-elisp))))
    (unless (stringp state)
      (error "Unexpected frame state: %S" state))
    (let ((pending (alist-get 'pending-display
                              (json-parse-string state :object-type 'alist
                                                 :null-object nil))))
      (when (and (numberp pending) (> pending 0) (<= pending 2.0))
        (sit-for (+ pending 0.05))
        (setq state (read (llm-test--eval-in-emacs
                           emacs-info llm-test--frame-state-elisp)))
        (unless (stringp state)
          (error "Unexpected frame state: %S" state))))
    state))

(defconst llm-test--action-extension-schema
  '(:type "object"
          :properties
          (:actions
           (:type "array"
                  :items
                  (:type "object"
                         :properties
                         (:kind (:type "string"
                                       :enum ["command" "key" "buffer-input" "minibuffer-input" "wait"])
                                :value (:type "string")
                                :description (:type "string")
                                :context (:type "string"
                                                :enum ["buffer" "minibuffer" "key-prompt"]))
                         :required ["kind" "value" "description" "context"]
                         :additionalProperties :false)))
          :required ["actions"]
          :additionalProperties :false)
  "JSON schema for catalog expansion proposals.")

(defun llm-test--partition-catalog-actions (emacs-info reference items)
  "Validate JSON action alists ITEMS against REFERENCE in EMACS-INFO.
Return (ACCEPTED . REJECTIONS), where REJECTIONS are descriptive error strings."
  (unless (and (proper-list-p items) (< (length items) 17))
    (error "Catalog proposals require 0 to 16 actions"))
  (let* ((frame (when emacs-info
                  (json-parse-string (llm-test--decision-frame emacs-info)
                                     :object-type 'alist
                                     :false-object nil
                                     :null-object nil)))
         (has-input-request (and frame (alist-get 'input-request frame)))
         accepted rejections)
    (dolist (item items)
      (condition-case err
          (let* ((_ (unless (llm-test--json-object-p item)
                      (error "Action item must be a JSON object")))
                 (item-copy (copy-alist item))
                 (_ (when (and has-input-request
                               (equal (alist-get "kind" item-copy nil nil #'string=) "key")
                               (stringp (alist-get "value" item-copy nil nil #'string=))
                               (= (length (kbd (alist-get "value" item-copy nil nil #'string=))) 1))
                      (setf (alist-get "context" item-copy nil nil #'string=) "key-prompt")))
                 (action (llm-test--parse-action-item item-copy)))
            (pcase (llm-test--action-kind action)
              ('command
               (let ((name (symbol-name (llm-test--action-value action))))
                 (unless (or (and reference
                                  (member name (plist-get reference :commands)))
                             (and emacs-info
                                  (eq t (read (llm-test--eval-in-emacs
                                               emacs-info
                                               (format "(and (commandp (intern-soft %S)) t)"
                                                       name)))))
                             (and (not reference) (not emacs-info)))
                   (error "Unknown command: %s" name))))
              ('key
               (if (equal (llm-test--action-context action) "key-prompt")
                   (unless (= (length (kbd (llm-test--action-value action))) 1)
                     (error "Prompt reply must be one key"))
                 (when emacs-info
                   (let ((binding
                          (read (llm-test--eval-in-emacs
                                 emacs-info
                                 (format
                                  "(with-current-buffer (window-buffer (selected-window))
                                     (let ((binding (key-binding (kbd %S))))
                                       (and (commandp binding) binding)))"
                                  (llm-test--action-value action))))))
                     (unless (and (symbolp binding) binding
                                  (llm-test--user-command-p (symbol-name binding)))
                       (error "Unavailable or disallowed key: %s"
                              (llm-test--action-value action))))))))
            (push action accepted))
        (error
         (let ((reason (error-message-string err)))
           (llm-test--log "[Rejected extension action] %S (%s)" item reason)
           (push (format "%s %S: %s"
                         (or (and (llm-test--json-object-p item)
                                  (alist-get "kind" item nil nil #'string=))
                             "action")
                         (and (llm-test--json-object-p item)
                              (alist-get "value" item nil nil #'string=))
                         reason)
                 rejections)))))
    (cons (nreverse accepted) (nreverse rejections))))

(defun llm-test--validated-catalog-actions (emacs-info reference items)
  "Validate JSON action alists ITEMS against REFERENCE in EMACS-INFO."
  (car (llm-test--partition-catalog-actions emacs-info reference items)))

(defun llm-test--extend-decision-catalog
    (provider emacs-info context &optional reference)
  "Ask PROVIDER for missing user operations for CONTEXT in EMACS-INFO.
Reuses cached REFERENCE when supplied instead of rescanning Emacs."
  (unless (memq 'json-response (llm-capabilities provider))
    (error "Catalog provider does not advertise JSON schema support"))
  (let* ((ref (or reference (llm-test--planning-reference emacs-info "" "")))
         (full-context
          (format "Active native key commands:\n%S\nNative help:\n%s\n\n%s"
                  (when emacs-info (llm-test--decision-key-actions emacs-info))
                  (or (plist-get ref :docs) "")
                  context))
         (prompt
          (llm-test--make-structured-prompt
           provider
           full-context
           (concat
            "Extend an Emacs decision agent's action catalog for its current "
            "goal and frame. Return 1 to 16 independent user operations "
            "(command, key, buffer-input, minibuffer-input, or wait). "
            "Context is buffer, minibuffer, or key-prompt. "
            "Include wait ONLY for an active asynchronous operation. "
            "Pair prompting commands with separate minibuffer-input and key RET. "
            "Copy exact runtime values from the CURRENT frame. "
            "Never propose buffer-input when the selected window is read-only; "
            "use key or command actions instead. "
            "To clear incorrect minibuffer input, propose C-a and C-k before "
            "typing the replacement. Never change assertions or propose eval, "
            "file-loading, or shell commands.")
           llm-test--action-extension-schema)))
    (llm-test--log "[Catalog extension request]\n%s" full-context)
    (llm-test--chat-json-with-retry
     provider prompt "Catalog extension"
     (lambda (object)
       (let* ((items (alist-get "actions" object nil nil #'string=))
              (partition (llm-test--partition-catalog-actions emacs-info ref items))
              (accepted (car partition))
              (rejections (cdr partition)))
         (or accepted
             (error "Catalog extension contained no valid operations%s"
                    (if rejections
                        (format " (rejected: %s)"
                                (mapconcat #'identity rejections "; "))
                      ""))))))))

(defun llm-test--review-decision-progress
    (provider emacs-info context &optional pending-prerequisite reference)
  "Ask PROVIDER to review a stalled decision route for CONTEXT in EMACS-INFO.
PENDING-PREREQUISITE constrains whether `complete-prerequisite' is allowed.
Reuses cached REFERENCE when supplied."
  (unless (memq 'json-response (llm-capabilities provider))
    (error "Review provider does not advertise JSON schema support"))
  (let* ((ref (or reference (llm-test--planning-reference emacs-info "" "")))
         (action-items (plist-get (plist-get (plist-get llm-test--action-extension-schema
                                                        :properties) :actions)
                                  :items))
         (schema
          `(:type "object"
                  :properties
                  (:status (:type "string"
                                  :enum ["complete-prerequisite" "reconsider" "verify" "recover" "stop"])
                           :evidence (:type "string")
                           :actions (:type "array" :items ,action-items))
                  :required ["status" "evidence" "actions"]
                  :additionalProperties :false))
         (full-context
          (format "Active native key commands:\n%S\n\n%s"
                  (when emacs-info (llm-test--decision-key-actions emacs-info))
                  context))
         (prompt
          (llm-test--make-structured-prompt
           provider
           full-context
           (concat
            "Review a decision-driven Emacs test agent using the current frame "
            "and recorded history. Return one status:\n"
            "- complete-prerequisite: ONLY when the current pending observed "
            "prerequisite's original work is complete (actions=[]).\n"
            "- reconsider: ONLY when original work is complete and no correction "
            "is needed so the decision model should re-judge the assertion (actions=[]).\n"
            "- verify: ONLY when no prerequisite is pending, original work is "
            "complete, and visible UI evidence directly satisfies the current "
            "assertion (for example, an absence/negative or conditional guard "
            "assertion like 'No errors occur' when the UI and echo area show "
            "no contradicting text) with no contradiction (actions=[]). Never "
            "use verify for a false, unverified, or contradicted assertion.\n"
            "- recover: when required work remains or cursor/selection/input needs "
            "correction; propose normal user actions.\n"
            "- stop: when a failure or deliberately false assertion is supported "
            "after its requested operations, or no recovery exists (actions=[]).\n"
            "Never propose buffer-input for a read-only window (use key or command). "
            "Judge assertions by their authoritative Original assertion source, "
            "not extra unrequested details added in a paraphrase. "
            "Never modify assertions, fabricate passing text for a false check, "
            "or propose eval/load/shell commands. Completed prompts need not remain "
            "visible when recorded actions and UI show completion.")
           schema)))
    (llm-test--log "[Progress review request]\n%s" full-context)
    (llm-test--chat-json-with-retry
     provider prompt "Progress review"
     (lambda (object)
       (let ((status (alist-get "status" object nil nil #'string=))
             (evidence (alist-get "evidence" object nil nil #'string=))
             (items (alist-get "actions" object nil nil #'string=)))
         (unless (and (member status '("complete-prerequisite" "reconsider" "verify" "recover" "stop"))
                      (stringp evidence) (< 0 (length evidence) 2001)
                      (listp items))
           (error "Invalid progress review response: requires status (complete-prerequisite, reconsider, verify, recover, or stop), non-empty evidence string, and actions array"))
         (when (and (equal status "complete-prerequisite")
                    (not (eq (car pending-prerequisite) 'observed)))
           (if pending-prerequisite
               (error "Review cannot use complete-prerequisite to bypass native %s requirement %S; use recover to propose actions that execute it, or stop if impossible"
                      (car pending-prerequisite) (cadr pending-prerequisite))
             (error "Review cannot use complete-prerequisite when no observed prerequisite is pending; use reconsider, verify, recover, or stop instead")))
         (when (and (equal status "verify") pending-prerequisite)
           (error "Review cannot use verify while prerequisite %S is pending; use complete-prerequisite, recover, or stop instead"
                  pending-prerequisite))
         (when (and (member status '("complete-prerequisite" "reconsider" "verify" "stop")) items)
           (error "Status %S requires actions=[]; either omit actions or use status \"recover\""
                  status))
         (let* ((partition (when items
                             (llm-test--partition-catalog-actions emacs-info ref items)))
                (accepted (car partition))
                (rejections (cdr partition)))
           (when (and (equal status "recover") (not accepted))
             (error "Recovery review has no valid operations%s"
                    (if rejections
                        (format " (rejected: %s)"
                                (mapconcat #'identity rejections "; "))
                      "; propose at least one valid user action")))
           (list :status (intern status) :evidence evidence :actions accepted)))))))

(defun llm-test--action-applicable-p (action frame)
  "Return non-nil when ACTION is applicable in FRAME."
  (let* ((active (alist-get 'active (alist-get 'minibuffer frame)))
         (reader (alist-get 'input-request frame))
         (selection (and (alist-get 'selection-active frame) (not active)))
         (controls (alist-get 'selection-controls frame))
         (window (seq-find
                  (lambda (w)
                    (equal (alist-get 'number w)
                           (alist-get 'number (alist-get 'selected-window frame))))
                  (append (alist-get 'windows frame) nil)))
         (kind (llm-test--action-kind action))
         (value (llm-test--action-value action))
         (context (llm-test--action-context action)))
    (pcase kind
      ('wait (not (or active reader selection (alist-get 'isearch-active frame))))
      ('focus-window
       (and (not (or active reader (alist-get 'isearch-active frame)))
            (not (equal value (alist-get 'number (alist-get 'selected-window frame))))
            (seq-some
             (lambda (w)
               (and (equal value (alist-get 'number w))
                    (equal (llm-test--action-buffer action) (alist-get 'buffer w))))
             (append (alist-get 'windows frame) nil))))
      ('minibuffer-input active)
      ('command (and (not (or active reader))
                     (or (not selection)
                         (member (symbol-name value) (mapcar #'cdr controls)))))
      ('buffer-input
       (and (not (or active reader selection))
            (or (not (alist-get 'read-only window))
                (alist-get 'isearch-active frame))))
      ('key
       (and (or (not selection)
                (alist-get (intern value) controls)
                (member value '("C-g" "C-h b" "C-h m")))
            (pcase context
              ("buffer"
               (and (not reader)
                    (or (not active)
                        ;; Allow single-char keys explicitly rebound by a
                        ;; specialized minibuffer keymap (e.g. calcDigit-map).
                        (and (= (length value) 1)
                             (let ((b (alist-get (intern value)
                                                 (alist-get 'key-bindings frame))))
                               (and (stringp b)
                                    (not (equal b "self-insert-command"))))))))
              ("minibuffer" active)
              ("key-prompt" reader)
              (_ (not reader))))))))

(defun llm-test--action-label (action frame)
  "Describe ACTION's execution semantics in FRAME for the decision model."
  (let ((kind (llm-test--action-kind action))
        (value (llm-test--action-value action))
        (desc (llm-test--action-description action))
        (context (llm-test--action-context action)))
    (pcase kind
      ('wait
       (let ((secs (if (and (numberp value) (> value 0)) value 3)))
         (format "wait/Wait %s seconds for an ongoing asynchronous operation, then observe again"
                 secs)))
      ('focus-window
       (format "focus-window/Select visible window %d showing %S (currently %S)"
               value (llm-test--action-buffer action)
               (alist-get 'buffer (alist-get 'selected-window frame))))
      ((or 'buffer-input 'minibuffer-input)
       (format "%s/Type EXACT literal %S: %s" kind value desc))
      ('command
       (format "command/Run %s interactively, without arguments" value))
      ('key
       (let ((binding (or (llm-test--action-binding action)
                          (alist-get (intern value)
                                     (alist-get 'key-bindings frame)))))
         (format "key/Send %s to %s%s%s"
                 value (or context "the current UI")
                 (if binding (format " (currently %s)" binding) "")
                 (if (and (equal context "buffer")
                          (not (llm-test--action-binding action)))
                     (format "; %s (acts at current cursor)" desc) "")))))))

(defun llm-test--confirmation-action-p (action frame)
  "Return non-nil when ACTION confirms the active prompt or selection in FRAME."
  (let ((kind (llm-test--action-kind action))
        (value (llm-test--action-value action)))
    (and (or (alist-get 'active (alist-get 'minibuffer frame))
             (alist-get 'selection-active frame))
         (or (and (eq kind 'key) (equal value "RET"))
             (and (eq kind 'command)
                  (equal (symbol-name value)
                         (alist-get 'RET (alist-get 'selection-controls frame))))))))

(defun llm-test--history-context (history)
  "Format HISTORY, bounding older visual snapshots while retaining events."
  (let ((remaining llm-test--history-snapshot-budget)
        (kept nil))
    (dolist (entry history)
      (if (string-prefix-p "Milestone " entry)
          (when (>= remaining (length entry))
            (cl-decf remaining (length entry))
            (push entry kept))
        (push entry kept)))
    (mapconcat #'identity kept "\n")))

(defun llm-test--evidence-verdict (supported contradicted)
  "Map Boolean SUPPORTED and CONTRADICTED answers to a choice verdict."
  (let ((sup (and (llm-decision-bool-p supported)
                  (llm-decision-bool-confidence supported)))
        (con (and (llm-decision-bool-p contradicted)
                  (llm-decision-bool-confidence contradicted))))
    (cond
     ((and sup con (>= sup llm-test--evidence-threshold)
           (< con llm-test--evidence-threshold))
      (make-llm-decision-choice :choice 'verify :confidence sup))
     ((and sup con (>= con llm-test--evidence-threshold)
           (< sup llm-test--evidence-threshold))
      (make-llm-decision-choice :choice 'fail :confidence con))
     (t (make-llm-decision-choice :choice 'continue :confidence 1.0)))))

(defun llm-test--action-catalog (emacs-info stage pool frame)
  "Combine STAGE suggestions, POOL actions, and FRAME bindings in EMACS-INFO."
  (let* ((reader (alist-get 'input-request frame))
         (context (cond (reader "key-prompt")
                        ((alist-get 'active (alist-get 'minibuffer frame))
                         "minibuffer")
                        (t "buffer")))
         (actions
          (append
           (plist-get stage :actions)
           pool
           (cl-loop for w in (append (alist-get 'windows frame) nil)
                    collect (make-llm-test--action
                             :kind 'focus-window
                             :value (alist-get 'number w)
                             :description "Select this visible window"
                             :context "window"
                             :buffer (alist-get 'buffer w)))
           (cl-loop for req in (plist-get stage :requirements)
                    when (eq (car req) 'command)
                    collect (make-llm-test--action
                             :kind 'command
                             :value (intern (cadr req))
                             :description "Requested native command"
                             :context "buffer")))))
    (unless reader
      (dolist (binding (llm-test--decision-key-actions emacs-info))
        (when (and (llm-test--user-command-p (cdr binding))
                   ;; Avoid splitting probability across a command and its key alias.
                   (not (seq-some
                         (lambda (a)
                           (and (eq (llm-test--action-kind a) 'command)
                                (equal (symbol-name (llm-test--action-value a))
                                       (cdr binding))))
                         actions)))
          (setq actions
                (append actions
                        (list (make-llm-test--action
                               :kind 'key
                               :value (car binding)
                               :description (format "Native %s (%s)"
                                                    (cdr binding) (car binding))
                               :context context
                               :binding (intern (cdr binding)))))))))
    (let (seen result)
      (dolist (action actions)
        (let ((key (list (llm-test--action-kind action)
                         (llm-test--action-value action)
                         (llm-test--action-context action))))
          (when (and (llm-test--action-applicable-p action frame)
                     (not (member key seen)))
            (push key seen)
            (push action result))))
      (nreverse result))))

(defun llm-test--compact-observation (frame)
  "Retain compact visible FRAME evidence for intermediate assertions."
  (list (cons 'selected-window (alist-get 'selected-window frame))
        (cons 'windows
              (mapcar
               (lambda (window)
                 (seq-filter
                  (lambda (entry)
                    (memq (car entry)
                          '(number buffer mode header-line read-only point
                                   point-line point-column point-line-text
                                   visible-start visible-end point-min point-max
                                   display-transformed highlights lines)))
                  window))
               (append (alist-get 'windows frame) nil)))
        (cons 'isearch-active (alist-get 'isearch-active frame))
        (cons 'selection-active (alist-get 'selection-active frame))
        (cons 'selection-controls (alist-get 'selection-controls frame))
        (cons 'minibuffer (alist-get 'minibuffer frame))
        (cons 'input-request (alist-get 'input-request frame))))

(defun llm-test--operation-ledger (suggestions executed)
  "Format SUGGESTIONS with their actual execution counts in EXECUTED."
  (mapconcat
   (lambda (action)
     (format "(%s %S %S) -- executed %d times"
             (llm-test--action-kind action)
             (llm-test--action-value action)
             (llm-test--action-description action)
             (cl-count (llm-test--action-id action) executed :test #'equal)))
   (seq-remove (lambda (a) (eq (llm-test--action-kind a) 'verify)) suggestions)
   "\n"))

(defun llm-test--prerequisite-evidence-p (requirement frame action)
  "Return non-nil when native REQUIREMENT is satisfied by FRAME or ACTION."
  (let ((kind (car requirement))
        (value (cadr requirement)))
    (pcase kind
      ('command
       (or (seq-some (lambda (event) (equal value (alist-get 'command event)))
                     (alist-get 'command-events frame))
           (and action
                (equal value
                       (pcase (llm-test--action-kind action)
                         ('command (symbol-name (llm-test--action-value action)))
                         ('key (when-let* ((b (llm-test--action-binding action)))
                                 (symbol-name b))))))))
      ('key
       (and action
            (eq (llm-test--action-kind action) 'key)
            (equal value (llm-test--action-value action)))))))

(defun llm-test--action-with-binding (action frame)
  "Return ACTION with its live native binding attached from FRAME if absent."
  (if (and (eq (llm-test--action-kind action) 'key)
           (not (llm-test--action-binding action)))
      (let ((binding (alist-get (intern (llm-test--action-value action))
                                (alist-get 'key-bindings frame))))
        (if (and (stringp binding) (llm-test--user-command-p binding))
            (let ((copy (copy-llm-test--action action)))
              (setf (llm-test--action-binding copy) (intern binding))
              copy)
          action))
    action))

(defun llm-test--confirmation-approved-p (answers frame)
  "Return non-nil when confirmation in ANSWERS approves accepting FRAME."
  (let ((conf-answer (alist-get 'confirmation answers)))
    (and (llm-decision-bool-p conf-answer)
         (let ((mb (alist-get 'minibuffer frame))
               (conf (llm-decision-bool-confidence conf-answer)))
           (if (and (alist-get 'active mb)
                    (not (alist-get 'selection-active frame))
                    (> (or (alist-get 'input-length mb) 0) 0))
               (> conf 0.5)
             (>= conf llm-test--evidence-threshold))))))

(defun llm-test--defer-confirmation
    (provider frame catalog choices context confirmation)
  "Re-query PROVIDER excluding confirmation actions from CHOICES in FRAME.
CATALOG maps choice symbols to actions; CONTEXT and CONFIRMATION are logged."
  (let* ((controls (alist-get 'selection-controls frame))
         (alternatives
          (seq-remove
           (lambda (entry)
             (and (string-prefix-p "a" (symbol-name (car entry)))
                  (let ((a (nth (string-to-number (substring (symbol-name (car entry)) 1))
                                catalog)))
                    (or (llm-test--confirmation-action-p a frame)
                        (and (alist-get 'selection-active frame)
                             (not
                              (or (eq (llm-test--action-kind a) 'focus-window)
                                  (and (eq (llm-test--action-kind a) 'key)
                                       (alist-get (intern (llm-test--action-value a))
                                                  controls))
                                  (and (eq (llm-test--action-kind a) 'command)
                                       (member (symbol-name (llm-test--action-value a))
                                               (mapcar #'cdr controls))))))))))
           choices))
         (retry-context
          (format "%s\n\nConfirmation deferred: confirming the current prompt/selection as-is was rejected (confidence: %s). Choose a non-confirming action to adjust the input/selection, cancel, or expand the catalog."
                  context
                  (if (llm-decision-bool-p confirmation)
                      (format "%.2f" (llm-decision-bool-confidence confirmation))
                    "unknown")))
         (retry (when alternatives
                  (alist-get
                   'action
                   (llm-decide
                    provider
                    (list (make-llm-question-choice
                           :name 'action :choices alternatives
                           :instructions
                           "The current UI is not ready to confirm. Adjust the input/selection with its active controls, or cancel/recover."))
                    retry-context))))
         (choice (and (llm-decision-choice-p retry)
                      (llm-decision-choice-choice retry)))
         (confidence (and (llm-decision-choice-p retry)
                          (llm-decision-choice-confidence retry))))
    (llm-test--log "[Confirmation deferred] %S; alternatives %S"
                   confirmation alternatives)
    (if (assq choice alternatives)
        (cons choice confidence)
      (cons 'stuck nil))))

(defun llm-test--decision-questions
    (frame stage setup test check assertion-source pending-requirement
           verdict-choices catalog choices)
  "Build the `llm-decide' question list for one decision step.
FRAME, STAGE, SETUP, TEST, CHECK, ASSERTION-SOURCE, PENDING-REQUIREMENT,
VERDICT-CHOICES, CATALOG, and CHOICES describe the current step."
  (append
   (when (or (alist-get 'active (alist-get 'minibuffer frame))
             (alist-get 'selection-active frame))
     (list (make-llm-question-bool
            :name 'confirmation
            :instructions
            (if (alist-get 'active (alist-get 'minibuffer frame))
                (let* ((mb (alist-get 'minibuffer frame))
                       (input (alist-get 'input mb))
                       (is-default (alist-get 'is-default mb))
                       (purposes
                        (mapcar #'llm-test--action-description
                                (seq-filter
                                 (lambda (a)
                                   (and (eq (llm-test--action-kind a) 'minibuffer-input)
                                        (equal (llm-test--action-value a) input)))
                                 catalog)))
                       (source-note
                        (cond
                         ((and is-default purposes)
                          (format "This input was pre-populated by the command as its default value and matches suggested purposes: %S."
                                  purposes))
                         (is-default
                          "This input was pre-populated by the command as its default value (not typed by the agent); accept it unless the test requires a different value for this prompt.")
                         (t
                          (format "Suggested purposes: %S." purposes)))))
                  (format "Is the reply %S appropriate for the CURRENT prompt %S (cursor at %S)? %s Judge this prompt only."
                          input (alist-get 'prompt mb)
                          (alist-get 'point-index mb) source-note))
              (format "Is the current visible selection/placement ready to confirm for goal: %s? Judge this selection only."
                      (plist-get stage :goal)))
            :true-description "Current input or selection is appropriate to accept."
            :false-description "Adjust the input or selection before accepting.")))
   (when (and verdict-choices (not pending-requirement))
     (list
      (make-llm-question-bool
       :name 'work
       :instructions
       (concat
        (llm-test--original-work-scope setup test check) "\n\n"
        "Have all originally requested operations leading up to the CURRENT assertion completed with actual action/UI evidence? Earlier transient checks do not wait for later operations. Equivalent native actions are allowed unless a specific method was named.")
       :true-description "All requested operations for this assertion have completed."
       :false-description "Requested work is still incomplete.")
      (make-llm-question-bool
       :name 'supported
       :instructions
       (format "Does direct visible UI evidence support this assertion: %s? (Authoritative original source: %s — do not require extra details not in the original source). Use the current frame for final postconditions, or the recorded frame for a cited earlier transient state. For positive assertions, missing evidence is not support. For absence, negative, or conditional failure-guard assertions (e.g. 'no errors occur' or 'if X appears, fail'), the assertion IS supported when the relevant UI/buffer/echo area is visible and contains no contradicting or forbidden text."
               (llm-test--action-value check) assertion-source)
       :true-description "Visible UI supports the assertion (including absence of forbidden/error text for negative assertions)."
       :false-description "The assertion is false, contradicted, or required positive evidence is missing.")
      (make-llm-question-bool
       :name 'contradicted
       :instructions
       (format "Does direct visible UI evidence CONTRADICT this assertion: %s? (Authoritative original source: %s — do not treat extra details absent from the original source as a contradiction). Unfinished work or absent evidence is not a contradiction."
               (llm-test--action-value check) assertion-source)
       :true-description "Direct visible evidence contradicts the assertion."
       :false-description "No direct visible contradiction.")))
   (when (and verdict-choices (eq (car pending-requirement) 'observed))
     (list (make-llm-question-choice
            :name 'verdict
            :choices verdict-choices
            :instructions
            "Judge ONLY whether the CURRENT pending work-only goal has completed using actual actions, command events, and current or recorded frames. Completed prompts need not remain visible.")))
   (list (make-llm-question-choice
          :name 'action
          :choices choices
          :instructions
          "If the current assertion or goal is not ready to complete, choose the best next user action. Prefer the current frame over descriptions. Verify cursor target before context-sensitive commands, avoid repeating completed edits/toggles, and use extend only when a needed runtime value or operation is absent from the catalog."))))

(defun llm-test--run-decision-test (provider emacs-info setup test plan)
  "Run PLAN with decision PROVIDER against EMACS-INFO for SETUP and TEST."
  (let* ((stages (plist-get plan :stages))
         (reference (plist-get plan :reference))
         (suggestions (cl-loop for stage in stages
                               append (plist-get stage :actions)))
         (pool (seq-remove (lambda (a) (eq (llm-test--action-kind a) 'verify))
                           suggestions))
         (stage-index 0) (check-index 0) (step 0) (budget-used 0) (waits 0)
         (extensions 0) (reviews 0)
         (completed-requirements nil)
         (satisfied-requirements nil)
         (invoked-commands nil) (invoked-keys nil)
         (last-action nil) (command-sequence 0)
         (history nil) (executed nil) (seen nil) (last-observation nil)
         (last-state nil) (result nil) (last-input-state nil)
         (work-proof nil) (actions-since-progress 0)
         (print-escape-newlines t))
    (llm-test--eval-in-emacs
     emacs-info
     (format "(setq llm-test--observed-keys '%S llm-test--observed-modes '%S
                    llm-test--record-command-events t
                    llm-test--command-sequence 0 llm-test--command-events nil)"
             (delete-dups (cl-loop for a in suggestions
                                   when (eq (llm-test--action-kind a) 'key)
                                   collect (llm-test--action-value a)))
             (delete-dups
              (append (plist-get reference :modes)
                      (cl-loop for a in suggestions
                               when (and (eq (llm-test--action-kind a) 'command)
                                         (string-suffix-p
                                          "-mode"
                                          (symbol-name (llm-test--action-value a))))
                               collect (llm-test--action-value a))))))
    (while (and (not result) (< budget-used llm-test-decision-max-actions))
      (let* ((state (llm-test--decision-frame emacs-info))
             (frame (json-parse-string state :object-type 'alist
                                       :false-object nil :null-object nil))
             (events (seq-filter
                      (lambda (event) (> (alist-get 'sequence event) command-sequence))
                      (append (alist-get 'command-events frame) nil))))
        (dolist (event events)
          (push (alist-get 'command event) invoked-commands)
          (push (format "Native command invoked: %s" (alist-get 'command event))
                history)
          (setq command-sequence
                (max command-sequence (alist-get 'sequence event))))
        (setf (alist-get 'command-events frame) events)
        (let* ((stage (nth stage-index stages))
               (checks (seq-filter (lambda (a) (eq (llm-test--action-kind a) 'verify))
                                   (plist-get stage :actions)))
               (check (nth check-index checks))
               (assertion-source
                (mapconcat
                 (lambda (id)
                   (or (cdr (assoc id (llm-test--spec-source-lines setup test))) ""))
                 (and check (llm-test--action-source check)) "\n"))
               (mandatory
                (seq-filter (lambda (r)
                              (and (llm-test--mandatory-operation-p r setup test)
                                   (llm-test--operation-before-check-p r check)))
                            (plist-get stage :requirements)))
               (requirements
                (append mandatory
                        (when (and (null checks)
                                   (or (plist-get stage :actions)
                                       (plist-get stage :requirements)))
                          (list (list 'observed
                                      (format "Perform the original requested work for goal: %s"
                                              (plist-get stage :goal))))))))
          (when last-action
            (pcase (llm-test--action-kind last-action)
              ('command (push (symbol-name (llm-test--action-value last-action))
                              invoked-commands))
              ('key (push (llm-test--action-value last-action) invoked-keys)
                    (when-let* ((b (llm-test--action-binding last-action)))
                      (push (symbol-name b) invoked-commands)))))
          ;; Advance any satisfied native requirements by identity.
          (dolist (req requirements)
            (when (and (not (member req completed-requirements))
                       (or (and (nth 2 req)
                                (member req satisfied-requirements))
                           (llm-test--prerequisite-evidence-p req frame last-action)
                           ;; Setup requirements already executed in an earlier stage
                           ;; remain satisfied without forcing duplicate mode setup.
                           (and (nth 2 req)
                                (seq-every-p (lambda (id) (string-prefix-p "setup-" id))
                                             (nth 2 req))
                                (pcase (car req)
                                  ('command (member (cadr req) invoked-commands))
                                  ('key (member (cadr req) invoked-keys))))))
              (push req completed-requirements)
              (when (nth 2 req)
                (cl-pushnew req satisfied-requirements :test #'equal))
              (push (format "Prerequisite complete from UI/event evidence: %S" req)
                    history)
              (llm-test--log "[Prerequisite complete] %S" req)
              (setq last-action nil actions-since-progress 0)
              (when (eq (car req) 'command)
                (when-let* ((event (seq-find
                                    (lambda (ev)
                                      (equal (cadr req) (alist-get 'command ev)))
                                    events)))
                  (setq events
                        (seq-filter
                         (lambda (later)
                           (> (alist-get 'sequence later)
                              (alist-get 'sequence event)))
                         events))
                  (setf (alist-get 'command-events frame) events)))))
          (let* ((pending-requirement
                  (seq-find (lambda (r) (not (member r completed-requirements)))
                            requirements))
                 (advance (and (not pending-requirement) (null checks))))
            (if advance
                (progn
                  (push (format "Goal complete: %s" (plist-get stage :goal)) history)
                  (cl-incf stage-index)
                  (setq check-index 0 completed-requirements nil
                        last-action nil actions-since-progress 0)
                  (when (= stage-index (length stages))
                    (setq result
                          (make-llm-test-result
                           :passed-p t
                           :reason (format "All goals verified\n%s"
                                           (mapconcat #'identity
                                                      (reverse history) "\n"))))))
              (cl-incf step)
              (cl-incf budget-used)
              (let* ((verdict-choices
                      (cond
                       ((eq (car pending-requirement) 'observed)
                        `((complete . ,(format "Complete: %s" (cadr pending-requirement)))
                          (continue . "Continue: required work or evidence is still missing")))
                       (pending-requirement nil)
                       (t `((verify . ,(format "Verify/%s" (llm-test--action-value check)))
                            (fail . ,(format "Fail/Observed contradiction: %s"
                                             (llm-test--action-value check)))
                            (continue . "Continue: assertion evidence is still missing")))))
                     (observation (llm-test--compact-observation frame))
                     (input-state (list (alist-get 'minibuffer frame)
                                        (alist-get 'selection-active frame)
                                        (mapcar (lambda (w) (alist-get 'header-line w))
                                                (append (alist-get 'windows frame) nil))))
                     (catalog
                      (seq-remove
                       (lambda (a)
                         (and (not (eq (llm-test--action-kind a) 'wait))
                              (>= (cl-count (list stage-index observation
                                                  (llm-test--action-id a))
                                            seen :test #'equal)
                                  2)))
                       (llm-test--action-catalog emacs-info stage pool frame)))
                     (choices
                      (append
                       (cl-loop for a in catalog for i from 0
                                collect (cons (intern (format "a%d" i))
                                              (llm-test--action-label a frame)))
                       (when (< extensions llm-test--decision-max-extensions)
                         '((extend . "Request missing actions or exact runtime literal input from chat")))
                       '((stuck . "Stop: no useful operation remains and the goal cannot be judged")))))
                (unless (equal observation last-observation)
                  (push (format "Milestone %d observed visible state: %S"
                                (1+ stage-index) observation)
                        history))
                (unless (equal input-state last-input-state)
                  (push (format "UI input/status transition: %S" input-state) history))
                (setq last-input-state input-state
                      last-observation observation
                      last-state state
                      last-action nil)
                (let* ((context
                        (format "%s\nOriginal setup:\n%s\nOriginal test:\n%s\nInstructions:\n%s\nSuggested operations with execution counts:\n%s\nHistory:\n%s\nCURRENT goal %d/%d: %s\nPending prerequisite: %S\nCURRENT assertion%s: %s\nOriginal assertion source:\n%s\nCURRENT frame:\n%s"
                                llm-test--decision-observation-guide setup test
                                (plist-get plan :instructions)
                                (llm-test--operation-ledger suggestions executed)
                                (llm-test--history-context history)
                                (1+ stage-index) (length stages) (plist-get stage :goal)
                                pending-requirement
                                (if pending-requirement " (LOCKED)" "")
                                (and check (llm-test--action-value check))
                                assertion-source state))
                       (questions (llm-test--decision-questions
                                   frame stage setup test check assertion-source
                                   pending-requirement verdict-choices catalog choices))
                       (answers (llm-decide provider questions context))
                       (verdict
                        (if (and (not pending-requirement)
                                 (assq 'supported answers)
                                 (assq 'contradicted answers))
                            (llm-test--evidence-verdict
                             (alist-get 'supported answers)
                             (alist-get 'contradicted answers))
                          (alist-get 'verdict answers)))
                       (work (alist-get 'work answers))
                       (work-scope (when check
                                     (llm-test--original-work-scope setup test check)))
                       (work-ready
                        (or pending-requirement
                            (equal work-proof (list stage-index work-scope observation))
                            (and (llm-decision-bool-p work)
                                 (> (llm-decision-bool-confidence work) 0.5))))
                       (answer
                        (if (and work-ready (llm-decision-choice-p verdict)
                                 (assq (llm-decision-choice-choice verdict) verdict-choices)
                                 (memq (llm-decision-choice-choice verdict)
                                       '(complete verify fail))
                                 (>= (llm-decision-choice-confidence verdict)
                                     llm-test--decision-min-confidence))
                            verdict
                          (alist-get 'action answers)))
                       (choice (and (llm-decision-choice-p answer)
                                    (llm-decision-choice-choice answer)))
                       (confidence (and (llm-decision-choice-p answer)
                                        (llm-decision-choice-confidence answer)))
                       (minimum (if (assq choice choices)
                                    llm-test--action-min-confidence
                                  llm-test--decision-min-confidence)))
                  (llm-test--log "[Decision context %d]\n%s" step context)
                  (llm-test--log "[Decision choices] %S" choices)
                  (llm-test--log "[Work ready] %S; answer: %S" work-ready work)
                  (when (or (assq 'supported answers)
                            (assq 'contradicted answers)
                            verdict)
                    (llm-test--log "[Evidence] supported: %S; contradicted: %S; verdict: %S"
                                   (alist-get 'supported answers)
                                   (alist-get 'contradicted answers)
                                   verdict))
                  (when (and (assq choice choices)
                             (string-prefix-p "a" (symbol-name choice))
                             (llm-test--confirmation-action-p
                              (nth (string-to-number (substring (symbol-name choice) 1))
                                   catalog)
                              frame)
                             (not (llm-test--confirmation-approved-p answers frame)))
                    (let ((deferred (llm-test--defer-confirmation
                                     provider frame catalog choices context
                                     (alist-get 'confirmation answers))))
                      (setq choice (car deferred)
                            confidence (cdr deferred))))
                  (llm-test--log "[Decision %d] %s (%s)" step choice confidence)
                  (when (or (not (or (assq choice choices)
                                     (and (assq choice verdict-choices)
                                          (memq choice '(complete verify fail))
                                          work-ready)))
                            (not confidence)
                            (< confidence minimum))
                    (setq choice 'extend))
                  ;; Trigger progress review on failure, stuck, stalled loop, or exhausted extend.
                  (when (and (or (memq choice '(stuck fail))
                                 (and (> llm-test--review-after-actions 0)
                                      (not (memq choice '(complete verify fail)))
                                      (>= actions-since-progress
                                          llm-test--review-after-actions))
                                 (and (eq choice 'extend)
                                      (>= extensions llm-test--decision-max-extensions)))
                             (< reviews llm-test--decision-max-reviews))
                    (cl-incf reviews)
                    (let ((stalled-actions actions-since-progress))
                      (setq actions-since-progress 0)
                      (condition-case err
                        (let ((review
                               (llm-test--review-decision-progress
                                (llm-test--planner-provider) emacs-info
                                (format "%s\nProposed next decision: %s\nActions since last progress: %d."
                                        context choice stalled-actions)
                                (or pending-requirement
                                    (when (not work-ready)
                                      (list 'observed work-scope)))
                                reference)))
                          (push (format "Progress review: %S" review) history)
                          (pcase (plist-get review :status)
                            ('reconsider (setq choice 'reviewed))
                            ('verify
                             (let ((con (and (llm-decision-bool-p
                                              (alist-get 'contradicted answers))
                                             (llm-decision-bool-confidence
                                              (alist-get 'contradicted answers)))))
                               (cond
                                ((and (not pending-requirement) check work-ready
                                      (not (eq choice 'fail))
                                      (not (and con
                                                (>= con llm-test--evidence-threshold))))
                                 (setq choice 'verify
                                       confidence "progress-review"))
                                ((and (not pending-requirement) check (not work-ready)
                                      (not (eq choice 'fail))
                                      (not (and con
                                                (>= con llm-test--evidence-threshold))))
                                 (setq work-proof (list stage-index work-scope observation)
                                       choice 'reviewed))
                                (t (setq choice 'reviewed)))))
                            ('complete-prerequisite
                             (if pending-requirement
                                 (setq choice 'complete)
                               (setq work-proof (list stage-index work-scope observation)
                                     choice 'reviewed)))
                            ('recover
                             (setq pool (append (plist-get review :actions) pool)
                                   choice 'reviewed))
                            ('stop
                             (setq result (make-llm-test-result
                                           :passed-p nil
                                           :reason (format "Stopped after review: %s\n%s"
                                                           (plist-get review :evidence)
                                                           state))
                                   choice 'reviewed))))
                        (error (push (format "Progress review error: %s"
                                             (error-message-string err))
                                     history)))))
                  (pcase choice
                    ('reviewed nil)
                    ('complete
                     (push pending-requirement completed-requirements)
                     (push (format "Prerequisite observed: %S" pending-requirement) history)
                     (setq actions-since-progress 0))
                    ('stuck
                     (setq result (make-llm-test-result
                                   :passed-p nil
                                   :reason "No useful action remains")))
                    ('extend
                     (if (>= extensions llm-test--decision-max-extensions)
                         (setq result (make-llm-test-result
                                       :passed-p nil
                                       :reason "Catalog expansion budget exhausted"))
                       (cl-incf extensions)
                       (condition-case err
                           (let ((extra (llm-test--extend-decision-catalog
                                         (llm-test--planner-provider) emacs-info
                                         context reference)))
                             (setq pool (append extra pool))
                             (push (format "Requested catalog expansion %d: %S"
                                           extensions extra)
                                   history))
                         (error
                          (push (format "Catalog expansion error: %s"
                                        (error-message-string err))
                                history)))))
                    ('fail
                     (setq result (make-llm-test-result
                                   :passed-p nil
                                   :reason (format "Observed contradiction: %s\n%s"
                                                   (llm-test--action-value check) state))))
                    ('verify
                     (push (format "Verify %S: confidence %s"
                                   (llm-test--action-value check) confidence)
                           history)
                     (cl-incf check-index)
                     (setq actions-since-progress 0)
                     (when (= check-index (length checks))
                       (cl-incf stage-index)
                       (setq check-index 0 completed-requirements nil)
                       (when (= stage-index (length stages))
                         (setq result
                               (make-llm-test-result
                                :passed-p t
                                :reason (format "All goals verified\n%s"
                                                (mapconcat #'identity
                                                           (reverse history) "\n")))))))
                    (_
                     (let ((action (nth (string-to-number (substring (symbol-name choice) 1))
                                        catalog)))
                       (push (list stage-index observation (llm-test--action-id action)) seen)
                       (condition-case err
                           (let ((outcome (llm-test--decision-act emacs-info action)))
                             (setq last-action (llm-test--action-with-binding action frame))
                             (push (llm-test--action-id action) executed)
                             (if (eq (llm-test--action-kind action) 'wait)
                                 (progn
                                   (cl-incf waits)
                                   (if (<= waits llm-test--decision-max-waits)
                                       (cl-decf budget-used)
                                     (cl-incf actions-since-progress)))
                               (cl-incf actions-since-progress))
                             (push (format "Action %S at selected UI %S => %s"
                                           action (alist-get 'selected-window frame) outcome)
                                   history)
                             (llm-test--log "[Decision action] %S => %s" action outcome)
                             (sit-for 0.1))
                         (error
                          (push (format "Execution error: %s" (error-message-string err))
                                history)))))))))))))
    (setq llm-test--decision-history (reverse history))
    (or result
        (make-llm-test-result
         :passed-p nil
         :reason (format "Decision action budget exhausted\n%s" last-state)))))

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
           (let* ((pass-result (or (assoc-default "pass-test" tool-results)
                                   (assoc-default 'pass-test tool-results)))
                  (fail-result (or (assoc-default "fail-test" tool-results)
                                   (assoc-default 'fail-test tool-results))))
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
               (unless tool-results
                 (llm-chat-prompt-append-response
                  prompt
                  "Continue executing the test using tools, or call pass-test or fail-test now."
                  'user))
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
          (if (llm-test--decision-provider)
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
            (setq decision-plan
                  (llm-test--plan-decision-actions
                   (llm-test--planner-provider provider) group-setup
                   (llm-test-spec-description test-spec)
                   emacs-info decision-provider))
            (setq final-result
                  (llm-test--run-decision-test
                   decision-provider emacs-info group-setup
                   (llm-test-spec-description test-spec) decision-plan)))
        (error
         (llm-test--log "[Decision test error] %s" (error-message-string err))
         (setq final-result (make-llm-test-result
                             :passed-p nil :reason (error-message-string err))))))
    (if final-result
        (setq done t)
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
