;;; run.el --- Real-provider quality measurements -*- lexical-binding: t -*-

;; Copyright (C) 2026 Andrew Hyatt
;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;; This program is distributed without any warranty.  See the GNU General
;; Public License for details: <https://www.gnu.org/licenses/>.

;;; Commentary:
;; Real-provider scenarios with independent measurements and retained logs.

;;; Code:

;; This runner supplements the scenario verdict with independent postconditions.
;; Its oracles are never passed to either model.

(require 'llm-test)
(require 'llm-openai)
(require 'llm-typesafe)
(require 'json)

;; This model supports structured output, but is absent from the generic
;; Gemma entry in the current llm model table.  Use its public metadata API.
(dolist (model '("gemma-4-26b-a4b-it" "gemma-4-31b-it"))
  (llm-models-add :name model :symbol (intern model) :regex model
                  :capabilities '(generation tool-use reasoning json-response)
                  :context-length 262144))

(defvar llm-test-quality-chat-calls 0)
(defvar llm-test-quality-planner-calls 0)
(defvar llm-test-quality-fallback-calls 0)
(defvar llm-test-quality-extension-calls 0)
(defvar llm-test-quality-extension-seconds 0)
(defvar llm-test-quality-extending nil)
(defvar llm-test-quality-reviewing nil)
(defvar llm-test-quality-review-calls 0)
(defvar llm-test-quality-review-seconds 0)
(defvar llm-test-quality-decision-calls 0)
(defvar llm-test-quality-planner-seconds 0)
(defvar llm-test-quality-decision-seconds 0)

(defun llm-test-quality-time-planner (fn &rest args)
  "Measure synchronous planning FN with ARGS, including rejected drafts."
  (let ((start (float-time)))
    (unwind-protect (apply fn args)
      (cl-incf llm-test-quality-planner-seconds (- (float-time) start)))))

(advice-add 'llm-test--extend-decision-catalog :around
            (lambda (fn &rest args)
              (cl-incf llm-test-quality-extension-calls)
              (let ((llm-test-quality-extending t) (start (float-time)))
                (unwind-protect (apply fn args)
                  (cl-incf llm-test-quality-extension-seconds
                           (- (float-time) start))))))

(advice-add 'llm-test--review-decision-progress :around
            (lambda (fn &rest args)
              (cl-incf llm-test-quality-review-calls)
              (let ((llm-test-quality-reviewing t) (start (float-time)))
                (unwind-protect (apply fn args)
                  (cl-incf llm-test-quality-review-seconds
                           (- (float-time) start))))))

(advice-add 'llm-test--plan-decision-actions :around
            #'llm-test-quality-time-planner)

(defun llm-test-quality-count-chat (fn &rest args)
  "Count calls to chat FN with ARGS."
  (cl-incf llm-test-quality-chat-calls)
  (if (llm-chat-prompt-tools (nth 1 args))
      (cl-incf llm-test-quality-fallback-calls)
    (unless (or llm-test-quality-extending llm-test-quality-reviewing)
      (cl-incf llm-test-quality-planner-calls)))
  (apply fn args))

(defun llm-test-quality-count-decision (fn &rest args)
  "Count calls to decision FN with ARGS."
  (cl-incf llm-test-quality-decision-calls)
  (let* ((start (float-time)) (result (apply fn args)))
    (cl-incf llm-test-quality-decision-seconds (- (float-time) start))
    (llm-test--log "[Decision API result] %S" result)
    result))

(advice-add 'llm-chat-async :around #'llm-test-quality-count-chat)
(advice-add 'llm-decide :around #'llm-test-quality-count-decision)

(defun llm-test-quality-save-llm-log (&rest _)
  "Save conversations as they arrive, including runs that time out."
  (when-let* ((log (get-buffer "*llm log*"))
              (file (getenv "LLM_TEST_QUALITY_LLM_LOG")))
    (with-current-buffer log
      (write-region (point-min) (point-max) file nil 'silent))))

(advice-add 'llm--log :after #'llm-test-quality-save-llm-log)

(defun llm-test-quality-save-agent-log (&rest _)
  "Keep execution traces even if the outer process hits its deadline."
  (when-let* ((source llm-test--current-debug-file)
              (target (getenv "LLM_TEST_QUALITY_AGENT_LOG")))
    (when (file-exists-p source) (copy-file source target t))))
(advice-add 'llm-test--log :after #'llm-test-quality-save-agent-log)

(defun llm-test-quality-response-metadata (_provider response)
  "Log timing-relevant RESPONSE metadata without request headers."
  (llm-test--log "[Chat response metadata] %S"
                 (seq-filter (lambda (entry)
                               (memq (car entry) '(id model provider usage)))
                             response)))

(advice-add 'llm-provider-chat-extract-result :before
            #'llm-test-quality-response-metadata)

(defun llm-test-quality-oracle (name index info)
  "Independently check scenario NAME at INDEX in subprocess INFO."
  (let ((code
         (pcase (cons name index)
           (`("visual-line-mode" . 1)
            "(with-current-buffer \"test-wrap\"
               (and visual-line-mode (> (buffer-size) 80)
                    (not (string-match-p \"\\n\" (buffer-string)))
                    (> (length (llm-test--window-lines (selected-window))) 1)))")
           (`("ido switching" . 1)
            "(and ido-mode (equal (buffer-name (window-buffer (selected-window)))
                                  \"orchard-beta\")
                  (not (active-minibuffer-window))
                  (get-buffer \"orchard-alpha\") (get-buffer \"orchard-gamma\"))")
           (`("org task editing" . 1)
            "(with-current-buffer \"project-tasks\"
               (and (eq major-mode 'org-mode)
                    (equal (string-trim (buffer-string))
                           \"* DONE Write report\\n* TODO Review report\")))")
           (`("org task editing" . 2)
            "(with-current-buffer \"project-tasks\"
               (and (eq major-mode 'org-mode)
                    (equal (string-trim (buffer-string))
                           \"* Project\\n** TODO Second task\\n*** TODO First task\")))")
           (`("org task editing" . 3)
            "(with-current-buffer \"project-tasks\"
               (and (eq major-mode 'org-mode)
                    (equal (replace-regexp-in-string \"^[ \\t]+\" \"\"
                                                    (string-trim (buffer-string)))
                           \"* Packing [1/2]\\n- [X] Passport\\n- [ ] Tickets\")))")
           (`("org task editing" . 4)
            "(with-current-buffer \"project-tasks\"
               (equal (string-trim (buffer-string)) \"* DONE Write report\"))")
           (`("org task editing" . 5)
            "(with-current-buffer \"project-tasks\"
               (save-excursion
                 (goto-char (point-min))
                 (and (equal (org-get-todo-state) \"TODO\")
                      (equal (org-get-heading t t t t) \"Submit application\")
                      (equal (sort (org-get-tags nil t) #'string<)
                             '(\"urgent\" \"work\"))
                      (string-match-p \"2030-06-15\"
                                      (or (org-entry-get nil \"DEADLINE\") \"\")))))")
           (`("interactive editing" . 1)
            "(with-current-buffer \"replace-practice\"
               (and (equal (buffer-string) \"blue green blue yellow blue\")
                    (not (active-minibuffer-window))))")
           (`("fido-mode completion" . ,case)
            (format
             "(and fido-mode
                   (equal (buffer-name (window-buffer (selected-window))) %S)
                   (not (active-minibuffer-window))
                   (get-buffer \"alpha-buf\") (get-buffer \"beta-buf\")
                   (get-buffer \"gamma-buf\"))"
             (if (= case 1) "alpha-buf" "gamma-buf")))
           (`("basic editing" . 2)
            "(with-current-buffer \"test-buffer\"
               (and (eq major-mode 'text-mode) (zerop (buffer-size))
                    (consp buffer-undo-list)))")
           (`("UI exploration" . 1)
            "(with-current-buffer (window-buffer (selected-window))
               (and (not (active-minibuffer-window))
                    (equal (buffer-name) \"*Exploration Panel*\")
                    (string-match-p \"Access granted\" (buffer-string))
                    llm-test-quality-panel-granted))")
           (`("UI exploration" . 2)
            "(with-current-buffer (window-buffer (selected-window))
               (and (get-buffer \"*Buffer List*\")
                    llm-test-quality-menu-selected
                    (equal (buffer-name) llm-test-quality-target-name)
                    (string-match-p \"Found by exploring\" (buffer-string))))")
           (`("EKG task insertion" . ,case)
            (format
             "(and (not (active-minibuffer-window))
                   (with-current-buffer \"*ekg-org-tasks*\"
                     (not ekg-org-view--insert-overlay))
                   (let* ((roots (ekg-org-view--sorted-top-level))
                          (titles (mapcar #'ekg-org--note-title roots)))
                     (and (equal titles '%S)
                          (seq-every-p (lambda (n) (equal (ekg-org--state n) \"TODO\")) roots)
                          %s)))"
             (if (= case 1) '("Do my taxes")
               '("Do my taxes" "Celebrate with a nice dinner out"))
             (cond
              ((= case 1) "t")
              ((= case 3)
               "(let ((children (ekg-org-get-child-notes-of-id
                                 (ekg-note-id (car roots)))))
                  (and children
                       (seq-some (lambda (n) (equal (ekg-org--state n) \"TODO\"))
                                 children)))")
              (t "(equal (sort (mapcar #'ekg-org--note-title
                              (ekg-org-get-child-notes-of-id
                               (ekg-note-id (car roots)))) #'string<)
                       '(\"Gather receipts\" \"Submit return\"))"))))
           (_ (error "No independent oracle for %s/%s" name index)))))
    (equal "t" (llm-test--eval-in-emacs info (format "(and %s t)" code)))))

(let* ((credentials
        (json-parse-string
         (with-temp-buffer
           (insert-file-contents (getenv "LLM_TEST_QUALITY_CREDENTIALS"))
           (buffer-string)) :object-type 'plist))
       (llm-test-provider
        (make-llm-openrouter :key (plist-get credentials :openrouter)
                             :chat-model (or (getenv "LLM_TEST_QUALITY_MODEL")
                                             "google/gemma-4-26b-a4b-it")
                             :default-chat-non-standard-params
                             (append
                              `(("provider" . ((require_parameters . t)
                                               (sort . ,(or
                                                         (getenv "LLM_TEST_QUALITY_ROUTING")
                                                         "throughput")))))
                              (when (getenv "LLM_TEST_QUALITY_REASONING")
                                '(("reasoning" . ((effort . "low"))))))))
       (llm-test-planner-provider llm-test-provider)
       (llm-test-decision-provider
        (make-llm-typesafe :key (plist-get credentials :typesafe)))
       (llm-test-plan-decision-actions t)
       (llm-test-free-decision-actions (getenv "LLM_TEST_QUALITY_FREE"))
       (llm-test-free-check-actions (getenv "LLM_TEST_QUALITY_GUARD_ACTIONS"))
       (llm-test-decision-max-actions
        (if (getenv "LLM_TEST_QUALITY_FREE") 60 30))
       (llm-test-debug 'file)
       (llm-test-max-iterations 12)
       (llm-log t)
       (llm-warn-on-nonfree nil)
       (file (getenv "LLM_TEST_QUALITY_SCENARIO"))
       (index (string-to-number (or (getenv "LLM_TEST_QUALITY_INDEX") "1")))
       (group (llm-test--parse-yaml-file file))
       (spec (nth (1- index) (llm-test-group-tests group)))
       (info (llm-test--start-emacs
              :extra-load-path
              (when (equal (llm-test-group-name group) "EKG task insertion")
                (unless (getenv "LLM_TEST_QUALITY_EKG_DIRECTORY")
                  (error "EKG task-view scenarios require --ekg-directory"))
                load-path)
              :init-forms
              (cond
               ((equal (llm-test-group-name group) "UI exploration")
                `((load ,(expand-file-name
                          "fixtures.el" (file-name-directory load-file-name))
                        nil t)))
               ((equal (llm-test-group-name group) "EKG task insertion")
                `((load ,(expand-file-name
                          "ekg-fixtures.el" (file-name-directory load-file-name))
                        nil t))))))
       (start (float-time))
       (record nil))
  (with-temp-file (getenv "LLM_TEST_QUALITY_PROCESS")
    (insert (json-encode
             (list :server_name (plist-get info :server-name)
                   :socket_dir (plist-get info :socket-dir)))))
  (unwind-protect
      (condition-case err
          (let* ((result (llm-test--run-test
                          llm-test-provider info (llm-test-group-setup group) spec))
                 (elapsed (- (float-time) start))
                 (oracle (condition-case nil
                             (llm-test-quality-oracle
                              (llm-test-group-name group) index info)
                           (error nil)))
                 (passed (and (llm-test-result-passed-p result) t))
                 (expected-failure (and (llm-test-spec-expected-failure spec) t)))
            (setq record
                  (list :group (llm-test-group-name group) :index index
                        :seconds elapsed :chat_calls llm-test-quality-chat-calls
                        :planner_calls llm-test-quality-planner-calls
                        :fallback_chat_calls llm-test-quality-fallback-calls
                        :review_calls llm-test-quality-review-calls
                        :review_seconds llm-test-quality-review-seconds
                        :extension_calls llm-test-quality-extension-calls
                        :extension_seconds llm-test-quality-extension-seconds
                        :decision_calls llm-test-quality-decision-calls
                        :planner_seconds llm-test-quality-planner-seconds
                        :decision_seconds llm-test-quality-decision-seconds
                        :fallback (> llm-test-quality-fallback-calls 0)
                        :passed passed :oracle oracle
                        :correct (and oracle (eq passed (not expected-failure)))
                        :reason (llm-test-result-reason result))))
        (error
         (setq record (list :group (llm-test-group-name group) :index index
                            :seconds (- (float-time) start)
                            :error (error-message-string err) :correct nil))))
    (let ((log (get-buffer "*llm log*")))
      (when log
        (with-current-buffer log
          (write-region (point-min) (point-max)
                        (getenv "LLM_TEST_QUALITY_LLM_LOG") nil 'silent))))
    (llm-test--stop-emacs info))
  (princ (concat "QUALITY_RESULT " (json-encode record) "\n")))

;;; run.el ends here
