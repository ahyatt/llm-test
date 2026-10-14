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
            (when (and (boundp 'ekg-db) ekg-db) (ignore-errors (ekg-close)))
            (delete-directory llm-test-quality-ekg-directory t)))
(switch-to-buffer (get-buffer-create "*scratch*"))
(provide 'llm-test-quality-ekg-fixtures)
;;; ekg-fixtures.el ends here
