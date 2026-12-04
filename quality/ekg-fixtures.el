;;; ekg-fixtures.el --- Isolated EKG task-view fixtures -*- lexical-binding: t -*-
;; Copyright (C) 2026 Andrew Hyatt
;; SPDX-License-Identifier: GPL-3.0-or-later
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;; This program is distributed in the hope that it will be useful, but
;; WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See
;; <https://www.gnu.org/licenses/> for a copy of the license.
;;; Commentary:
;; Startup data only. Scenarios exercise the actual UI with real providers.
;;; Code:
(require 'ekg)
(require 'ekg-org)
(require 'ekg-agent)
(require 'llm-openai)
;; The current provider tool dispatcher still uses legacy `incf'.
(require 'cl-lib)
(unless (fboundp 'incf)
  (defalias 'incf #'cl-incf))

(when (= (string-to-number (getenv "LLM_TEST_QUALITY_INDEX")) 3)
  (dolist (model '("gemma-4-31b-it"))
    (llm-models-add :name model :symbol (intern model) :regex model
                    :capabilities '(generation tool-use reasoning json-response)
                    :context-length 262144))
  (let* ((credentials
          (json-parse-string
           (with-temp-buffer
             (insert-file-contents (getenv "LLM_TEST_QUALITY_CREDENTIALS"))
             (buffer-string)) :object-type 'plist))
         (provider
          (make-llm-openrouter
           :key (plist-get credentials :openrouter)
           :chat-model (getenv "LLM_TEST_QUALITY_MODEL")
           :default-chat-temperature 0
           :default-chat-non-standard-params
           `(("provider" . ((require_parameters . t)
                            (sort . ,(getenv "LLM_TEST_QUALITY_ROUTING"))))))))
    (setq ekg-llm-provider provider
          ekg-agent-org-plan-provider provider
          ekg-agent-org-plan-reasoning nil
          llm-log t llm-warn-on-nonfree nil)))

(defun llm-test-quality-ekg-save-inner-log (&rest _)
  "Retain the real application agent's conversations separately."
  (when-let* ((log (get-buffer "*llm log*"))
              (file (getenv "LLM_TEST_QUALITY_INNER_LLM_LOG")))
    (with-current-buffer log
      (write-region (point-min) (point-max) file nil 'silent))))
(advice-add 'llm--log :after #'llm-test-quality-ekg-save-inner-log)

(defvar llm-test-quality-ekg-directory (make-temp-file "llm-test-ekg-" t))
(setq ekg-db-file (expand-file-name "tasks.sqlite" llm-test-quality-ekg-directory)
      ekg-db nil
      ekg-confirm-on-buffer-kill nil)
(ekg-connect)
(ekg-org-add-schema)

(defun llm-test-quality-ekg-create-task (title &optional parent)
  "Provide startup task TITLE under PARENT through the native EKG API."
  (let ((result (ekg-agent-org--tool-add-item title "" nil parent "TODO" nil nil)))
    (unless (string-match "ID \\([0-9]+\\)" result)
      (error "EKG fixture task creation failed: %s" result))
    (string-to-number (match-string 1 result))))

(when (= (string-to-number (getenv "LLM_TEST_QUALITY_INDEX")) 2)
  (let ((parent (llm-test-quality-ekg-create-task "Do my taxes")))
    ;; Native ID generation documents about one creation per second.
    ;; Honor that startup API contract instead of overriding the generator.
    (sleep-for 1.1)
    (llm-test-quality-ekg-create-task "Gather receipts" parent)
    (sleep-for 1.1)
    (llm-test-quality-ekg-create-task "Submit return" parent)))

(add-hook 'kill-emacs-hook
          (lambda ()
            (llm-test-quality-ekg-save-inner-log)
            (when (and (boundp 'ekg-db) ekg-db) (ignore-errors (ekg-close)))
            (delete-directory llm-test-quality-ekg-directory t)))
(switch-to-buffer (get-buffer-create "*scratch*"))
(provide 'llm-test-quality-ekg-fixtures)
;;; ekg-fixtures.el ends here
