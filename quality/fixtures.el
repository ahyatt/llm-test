;;; fixtures.el --- Unfamiliar interactive UI fixtures -*- lexical-binding: t -*-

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
;; Independent UI fixtures whose runtime values are unknown to the planner.


;;; Code:

(defvar llm-test-quality-panel-token nil)
(defvar llm-test-quality-panel-granted nil)
(defvar llm-test-quality-menu-selected nil)
(defvar llm-test-quality-target-name nil)

(defun llm-test-quality-open-panel ()
  "Open a panel and ask for its visible one-time token.
The token is generated when the panel opens.  Enter it in the minibuffer.
A wrong reply leaves the panel open and asks again."
  (interactive)
  (setq llm-test-quality-panel-granted nil)
  (setq llm-test-quality-panel-token
        (substring (md5 (format "%s:%s" (float-time) (random))) 0 8))
  (switch-to-buffer (get-buffer-create "*Exploration Panel*"))
  (erase-buffer)
  (insert "One-time token: " llm-test-quality-panel-token "\n")
  (goto-char (point-min))
  (while (not (equal (read-string "Enter visible token: ")
                    llm-test-quality-panel-token))
    (message "That token does not match the visible panel"))
  (setq llm-test-quality-panel-granted t)
  (goto-char (point-max))
  (insert "Access granted\n"))

(setq llm-test-quality-target-name
      (format "exploration-%s-target"
              (substring (md5 (format "%s:%s" (float-time) (random))) 0 6)))
(with-current-buffer (get-buffer-create llm-test-quality-target-name)
  (insert "Found by exploring\n"))
(switch-to-buffer "*scratch*")

(load "buff-menu" nil t)
(dolist (command '(Buffer-menu-this-window Buffer-menu-select
                   Buffer-menu-other-window Buffer-menu-2-window))
  (advice-add command :after
              (lambda (&rest _)
                (when (equal (buffer-name (window-buffer (selected-window)))
                             llm-test-quality-target-name)
                  (setq llm-test-quality-menu-selected t)))))

(provide 'llm-test-quality-fixtures)
;;; fixtures.el ends here
