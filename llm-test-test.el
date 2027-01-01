;;; llm-test-test.el --- Tests for llm-test -*- lexical-binding: t -*-

;;; Commentary:
;; Tests for the llm-test YAML parsing and runtime behavior.

;;; Code:

(require 'llm-test)
(require 'ert)
(require 'json)
(require 'seq)

(defun llm-test-test--selected-window (state)
  "Return the selected window object from parsed frame STATE."
  (let ((windows (alist-get "windows" state nil nil #'string=))
        (sel-num (alist-get "number"
                            (alist-get "selected-window" state nil nil #'string=)
                            nil nil #'string=)))
    (seq-find (lambda (window)
                (equal (alist-get "number" window nil nil #'string=) sel-num))
              windows)))

(defun llm-test-test--selected-window-contents (info)
  "Return the visible contents of the selected window from INFO's frame state.
The frame state JSON stores visual lines as a \"lines\" array; this
function concatenates them into a single string."
  (let ((state (json-parse-string
                (read (llm-test--eval-in-emacs info
                                               llm-test--frame-state-elisp))
                :object-type 'alist
                :array-type 'list)))
    (let ((lines (alist-get "lines"
                            (llm-test-test--selected-window state)
                            nil nil #'string=)))
      (when lines
        (mapconcat #'identity lines "")))))

(defun llm-test-test--testscripts-directory ()
  "Return the absolute path to the sample YAML test scripts."
  (expand-file-name "testscripts"
                    (file-name-directory (locate-library "llm-test"))))

(llm-test-register-tests (llm-test-test--testscripts-directory))

(ert-deftest llm-test-parse-action-plan-and-channels ()
  "Stage plans parse actions, normalize channels, and accept JSON fences."
  (let* ((fenced
          "```json\n{\"instructions\":\"Enter name\",\"stages\":[{\"goal\":\"Named\",\"actions\":[{\"kind\":\"input\",\"value\":\"work\",\"description\":\"Type name\",\"optional\":false,\"context\":\"minibuffer\"},{\"kind\":\"key\",\"value\":\"Enter\",\"description\":\"Confirm\",\"optional\":false,\"context\":\"minibuffer\"},{\"kind\":\"wait\",\"value\":\"5\",\"description\":\"Wait\",\"optional\":true,\"context\":\"buffer\"}],\"checks\":[{\"text\":\"Selected\",\"source\":[\"test-1\"]}],\"requirements\":[]}]}\n```")
         (plan (llm-test--parse-action-plan fenced))
         (actions (plist-get (car (plist-get plan :stages)) :actions)))
    (should (equal (plist-get plan :instructions) "Enter name"))
    (should (eq (llm-test--action-kind (nth 0 actions)) 'minibuffer-input))
    (should (equal (llm-test--action-context (nth 0 actions)) "minibuffer"))
    (should (equal (llm-test--action-value (nth 1 actions)) "RET"))
    (should (equal (llm-test--action-value (nth 2 actions)) 5))
    (should (eq (llm-test--action-kind (nth 3 actions)) 'verify)))
  (should-error
   (llm-test--parse-action-plan
    "{\"instructions\":\"Reply\",\"stages\":[{\"goal\":\"G\",\"actions\":[{\"kind\":\"input\",\"value\":\"!\",\"description\":\"Reply\",\"optional\":false,\"context\":\"key-prompt\"}],\"checks\":[{\"text\":\"Done\",\"source\":[\"test-1\"]}],\"requirements\":[]}]}")))

(ert-deftest llm-test-minibuffer-input-strips-trailing-newlines ()
  "Trailing newlines on minibuffer input are stripped; bare newlines error."
  (let* ((response
          "{\"instructions\":\"Enter name\",\"stages\":[{\"goal\":\"Name\",\"actions\":[{\"kind\":\"minibuffer-input\",\"value\":\"fill-column\\n\",\"description\":\"Type name\",\"optional\":false,\"context\":\"minibuffer\"}],\"checks\":[{\"text\":\"Done\",\"source\":[\"test-1\"]}],\"requirements\":[]}]}")
         (plan (llm-test--parse-action-plan response))
         (action (car (plist-get (car (plist-get plan :stages)) :actions))))
    (should (eq (llm-test--action-kind action) 'minibuffer-input))
    (should (equal (llm-test--action-value action) "fill-column")))
  (should-error
   (llm-test--parse-action-plan
    "{\"instructions\":\"Confirm\",\"stages\":[{\"goal\":\"G\",\"actions\":[{\"kind\":\"minibuffer-input\",\"value\":\"\\n\",\"description\":\"Confirm\",\"optional\":false,\"context\":\"minibuffer\"}],\"checks\":[{\"text\":\"Done\",\"source\":[\"test-1\"]}],\"requirements\":[]}]}")))

(ert-deftest llm-test-stage-plan-preserves-repeated-actions ()
  "The same key at two points in a stage remains two occurrences."
  (let* ((plan (llm-test--parse-action-plan
                "{\"instructions\":\"Move twice\",\"stages\":[{\"goal\":\"At third line\",\"actions\":[{\"kind\":\"key\",\"value\":\"C-n\",\"description\":\"Next line\",\"optional\":false,\"context\":\"buffer\"},{\"kind\":\"key\",\"value\":\"C-n\",\"description\":\"Next line\",\"optional\":false,\"context\":\"buffer\"}],\"checks\":[{\"text\":\"At third line\",\"source\":[\"test-1\"]}],\"requirements\":[]}]}"))
         (actions (plist-get (car (plist-get plan :stages)) :actions)))
    (should (= (length actions) 3))
    (should (equal (nth 0 actions) (nth 1 actions)))))

(ert-deftest llm-test-planner-schema-requires-source-line-enum ()
  "Planner requests enumerate exact original source line IDs and valid kinds."
  (let ((prompt nil)
        (response
         "{\"instructions\":\"Open\",\"stages\":[{\"goal\":\"Opened\",\"actions\":[{\"kind\":\"command\",\"value\":\"text-mode\",\"description\":\"Enable text-mode\",\"optional\":false,\"context\":\"buffer\"}],\"checks\":[{\"text\":\"Done\",\"source\":[\"test-1\"]}],\"requirements\":[{\"kind\":\"command\",\"value\":\"text-mode\",\"source\":[\"setup-1\"]}]}]}"))
    (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
              ((symbol-function 'llm-chat-async)
               (lambda (_provider request success _error &rest _)
                 (setq prompt request)
                 (funcall success response)
                 nil)))
      (should (llm-test--plan-decision-actions nil "Enable text-mode." "Check result.")))
    (let* ((schema (llm-chat-prompt-response-format prompt))
           (stage-props (plist-get (plist-get (plist-get (plist-get schema :properties) :stages) :items) :properties))
           (action-props (plist-get (plist-get (plist-get stage-props :actions) :items) :properties))
           (kinds (append (plist-get (plist-get action-props :kind) :enum) nil))
           (check-sources (append (plist-get (plist-get (plist-get (plist-get (plist-get stage-props :checks) :items) :properties) :source) :items) nil)))
      (should (equal kinds '("command" "key" "buffer-input" "minibuffer-input" "request-input" "wait")))
      (should (equal (append (plist-get check-sources :enum) nil) '("setup-1" "test-1")))
      (should (stringp (json-serialize schema))))))

(ert-deftest llm-test-action-plan-requires-schema-capability ()
  "Action planning refuses providers without structured JSON schema support."
  (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) nil)))
    (should-error (llm-test--plan-decision-actions nil "setup" "test"))))

(ert-deftest llm-test-planner-rejects-omitted-setup-mode ()
  "Planning rejects drafts that drop an explicitly required setup mode."
  (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
            ((symbol-function 'llm-chat-async)
             (lambda (_provider _prompt success _error &rest _)
               (funcall success
                        "{\"instructions\":\"Skip setup\",\"stages\":[{\"goal\":\"Done\",\"actions\":[{\"kind\":\"buffer-input\",\"value\":\"hi\",\"description\":\"Type\",\"optional\":false,\"context\":\"buffer\"}],\"checks\":[{\"text\":\"Done\",\"source\":[\"test-1\"]}],\"requirements\":[]}]}")
               nil)))
    (should-error
     (llm-test--plan-decision-actions nil "Enable org-mode." "Check text."))))

(ert-deftest llm-test-planning-reference-loads-autoloaded-commands ()
  "Autoloaded entry commands like calc expose subcommands and live validation."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (let ((ref (llm-test--planning-reference
                    info "Start calc." "Open calc-tutorial.")))
          (should (member "calc-tutorial" (plist-get ref :commands)))
          (llm-test--eval-in-emacs
           info "(defun llm-test-dynamic-cmd () (interactive) nil)")
          (let ((accepted (llm-test--validated-catalog-actions
                           info '(:commands ())
                           '((("kind" . "command")
                              ("value" . "llm-test-dynamic-cmd")
                              ("description" . "Run dynamic command")
                              ("context" . "buffer"))))))
            (should (= (length accepted) 1))
            (should (eq (llm-test--action-value (car accepted))
                        'llm-test-dynamic-cmd))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-planning-reference-resolves-subprocess-only-mode ()
  "Modes loaded only in the subprocess via :init-forms are resolved and documented."
  (let ((info (llm-test--start-emacs
               :init-forms
               '((define-derived-mode llm-test-subproc-only-mode special-mode "SubOnly"
                   "Subprocess-only test mode."
                   (define-key llm-test-subproc-only-mode-map (kbd "z")
                     #'llm-test-subproc-only-cmd))
                 (defun llm-test-subproc-only-cmd ()
                   "Subprocess-only command docstring."
                   (interactive) nil)))))
    (unwind-protect
        (progn
          (should-not (fboundp 'llm-test-subproc-only-mode))
          (let ((ref (llm-test--planning-reference
                      info "Enable llm-test-subproc-only-mode." "Run the command.")))
            (should (memq 'llm-test-subproc-only-mode (plist-get ref :modes)))
            (should (member "llm-test-subproc-only-mode" (plist-get ref :commands)))
            (should (member "llm-test-subproc-only-cmd" (plist-get ref :commands)))
            (should (string-match-p "Subprocess-only test mode" (plist-get ref :docs)))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-validated-catalog-respects-null-input-request ()
  "A JSON null input-request must not rewrite keys to key-prompt or allow M-:."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (let* ((ref (llm-test--planning-reference info "" ""))
               (actions
                (llm-test--validated-catalog-actions
                 info ref
                 '((("kind" . "key") ("value" . "C-n") ("description" . "Next line") ("context" . "buffer"))
                   (("kind" . "key") ("value" . "M-:") ("description" . "Eval") ("context" . "buffer"))))))
          (should (= (length actions) 1))
          (should (equal (llm-test--action-value (car actions)) "C-n"))
          (should (equal (llm-test--action-context (car actions)) "buffer")))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-catalog-key-reply-uses-the-active-reader ()
  "A one-key recovery reply uses the live key reader's channel when active."
  (cl-letf (((symbol-function 'llm-test--decision-frame)
             (lambda (_) "{\"input-request\":{\"kind\":\"key\",\"prompt\":\"Replace?\"}}")))
    (let ((actions
           (llm-test--validated-catalog-actions
            'emacs nil
            '((("kind" . "key") ("value" . "!") ("description" . "Replace all")
               ("context" . "buffer"))))))
      (should (= (length actions) 1))
      (should (equal (llm-test--action-context (car actions)) "key-prompt")))))

(ert-deftest llm-test-catalog-extension-rejects-elisp-and-strips-fences ()
  "Catalog expansion strips JSON fences, drops invalid commands, and keeps valid ones."
  (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
            ((symbol-function 'llm-chat-async)
             (lambda (_provider _prompt success _error &rest _)
               (funcall success
                        "```json\n{\"actions\":[{\"kind\":\"command\",\"value\":\"eval-expression\",\"description\":\"Bad\",\"context\":\"buffer\"},{\"kind\":\"minibuffer-input\",\"value\":\"runtime-token\",\"description\":\"Enter observed token\",\"context\":\"minibuffer\"}]}\n```")
               nil)))
    (let ((actions (llm-test--extend-decision-catalog
                    nil nil "Context" '(:commands ("text-mode") :docs ""))))
      (should (= (length actions) 1))
      (should (eq (llm-test--action-kind (car actions)) 'minibuffer-input))
      (should (equal (llm-test--action-value (car actions)) "runtime-token")))))

(ert-deftest llm-test-user-command-p-allows-valid-symbols-and-blocks-unsafe ()
  "Command validator accepts real Emacs symbol names and blocks eval/load/shell."
  (dolist (ok '("org-todo" "c++-mode" "my-pkg/do-thing" "foo_bar" "set-variable"))
    (should (llm-test--user-command-p ok)))
  (dolist (bad '("eval-expression" "eval-buffer" "pp-eval-expression" "ielm"
                 "load-file" "load-library" "shell-command" "async-shell-command"
                 "eshell" "shell" "term" "ansi-term" "byte-compile-file"
                 "foo) (eval-buffer"))
    (should-not (llm-test--user-command-p bad))))

(ert-deftest llm-test-mandatory-operations-and-temporal-boundaries ()
  "Only verbatim source-named commands/keys are mandatory and scoped to checks."
  (let ((setup "Enable fido-mode.")
        (test "Press C-x b to switch.\nCheck prompt.\nPress RET to finish."))
    (should (llm-test--mandatory-operation-p '(key "C-x b" ("test-1")) setup test))
    (should (llm-test--mandatory-operation-p '(command "fido-mode" ("setup-1")) setup test))
    (should-not (llm-test--mandatory-operation-p '(key "C-n" ("test-1")) setup test))
    (let ((early-check (make-llm-test--action :kind 'verify :value "Prompt" :source '("test-2"))))
      (should (llm-test--operation-before-check-p '(key "C-x b" ("test-1")) early-check))
      (should-not (llm-test--operation-before-check-p '(key "RET" ("test-3")) early-check))
      (should-not (string-match-p "Press RET"
                                  (llm-test--original-work-scope setup test early-check))))))

(ert-deftest llm-test-setup-requirement-carries-across-stages ()
  "A setup command completed in an earlier stage is not re-required later."
  (let* ((calls 0)
         (executed nil)
         (plan (list :instructions "Enable org-mode then verify"
                     :stages
                     (list
                      (list :goal "Enable org-mode"
                            :actions
                            (list (make-llm-test--action :kind 'command :value 'org-mode
                                                         :description "Enable org" :context "buffer"))
                            :requirements '((command "org-mode" ("setup-1"))))
                      (list :goal "Verify content"
                            :actions
                            (list (make-llm-test--action :kind 'verify :value "Buffer ready"
                                                         :source '("test-1")))
                            :requirements '((command "org-mode" ("setup-1"))))))))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) "nil"))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 (concat "{\"selected-window\":{\"number\":0,\"buffer\":\"b\"},"
                         "\"windows\":[{\"number\":0,\"buffer\":\"b\",\"mode\":\"org-mode\",\"lines\":[\"\"]}],"
                         "\"minibuffer\":{\"active\":false}}")))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ action)
                 (push (llm-test--action-value action) executed)
                 "ok"))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-decide)
               (lambda (&rest _)
                 (cl-incf calls)
                 (pcase calls
                   (1 `((action . ,(make-llm-decision-choice :choice 'a0 :confidence 0.95))))
                   (2 `((verdict . ,(make-llm-decision-choice :choice 'complete :confidence 0.95))
                        (action . ,(make-llm-decision-choice :choice 'stuck :confidence 0.1))))
                   (_ `((work . ,(make-llm-decision-bool :confidence 0.95))
                        (supported . ,(make-llm-decision-bool :confidence 0.95))
                        (contradicted . ,(make-llm-decision-bool :confidence 0.05))
                        (action . ,(make-llm-decision-choice :choice 'stuck :confidence 0.1))))))))
      (let ((res (llm-test--run-decision-test
                  nil 'emacs "Enable org-mode." "Verify ready." plan)))
        (should (llm-test-result-passed-p res))
        (should (equal executed '(org-mode)))))))

(ert-deftest llm-test-duplicate-requirement-across-stages-satisfied-once ()
  "Identical requirements citing the same source line are satisfied once across stages."
  (let* ((calls 0)
         (executed nil)
         (plan (list :instructions "Run occur twice for two distinct steps"
                     :stages
                     (list
                      (list :goal "Prepare and run first occur"
                            :actions
                            (list (make-llm-test--action :kind 'command :value 'occur
                                                         :description "Run occur" :context "buffer"))
                            :requirements '((command "occur" ("test-2"))))
                      (list :goal "Duplicate stage with same occur source"
                            :actions
                            (list (make-llm-test--action :kind 'command :value 'occur
                                                         :description "Run occur" :context "buffer"))
                            :requirements '((command "occur" ("test-2"))))
                      (list :goal "Run distinct second occur and verify"
                            :actions
                            (list (make-llm-test--action :kind 'command :value 'occur
                                                         :description "Run occur again" :context "buffer")
                                  (make-llm-test--action :kind 'verify :value "Matches shown"
                                                         :source '("test-4")))
                            :requirements '((command "occur" ("test-3"))))))))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) "nil"))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 (concat "{\"selected-window\":{\"number\":0,\"buffer\":\"b\"},"
                         "\"windows\":[{\"number\":0,\"buffer\":\"b\",\"mode\":\"text-mode\",\"lines\":[\"\"]}],"
                         "\"minibuffer\":{\"active\":false}}")))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ action)
                 (push (llm-test--action-value action) executed)
                 "ok"))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-decide)
               (lambda (&rest _)
                 (cl-incf calls)
                 (pcase calls
                   ;; Stage 1: run occur for test-2, then complete stage 1.
                   (1 `((action . ,(make-llm-decision-choice :choice 'a0 :confidence 0.95))))
                   (2 `((verdict . ,(make-llm-decision-choice :choice 'complete :confidence 0.95))
                        (action . ,(make-llm-decision-choice :choice 'stuck :confidence 0.1))))
                   ;; Stage 2: duplicate (command "occur" ("test-2")) is already satisfied.
                   (3 `((verdict . ,(make-llm-decision-choice :choice 'complete :confidence 0.95))
                        (action . ,(make-llm-decision-choice :choice 'stuck :confidence 0.1))))
                   ;; Stage 3: distinct (command "occur" ("test-3")) still requires occur.
                   (4 `((action . ,(make-llm-decision-choice :choice 'a0 :confidence 0.95))))
                   (_ `((work . ,(make-llm-decision-bool :confidence 0.95))
                        (supported . ,(make-llm-decision-bool :confidence 0.95))
                        (contradicted . ,(make-llm-decision-bool :confidence 0.05))
                        (action . ,(make-llm-decision-choice :choice 'stuck :confidence 0.1))))))))
      (let ((res (llm-test--run-decision-test
                  nil 'emacs "Fresh session."
                  "Prepare buffer.\nRun occur first.\nRun occur second.\nVerify matches."
                  plan)))
        (should (llm-test-result-passed-p res))
        (should (equal executed '(occur occur)))))))

(ert-deftest llm-test-mandatory-requirements-work-out-of-source-order ()
  "Out-of-order stage requirements do not re-lock on earlier completed commands."
  (let* ((step 0)
         (executed nil)
         (plan (list :instructions "Switch then confirm"
                     :stages
                     (list (list :goal "Check prompt then confirm"
                                 :actions
                                 (list (make-llm-test--action :kind 'key :value "C-x b" :description "Switch" :context "buffer")
                                       (make-llm-test--action :kind 'verify :value "Prompt open" :source '("test-2"))
                                       (make-llm-test--action :kind 'key :value "RET" :description "Confirm" :context "minibuffer")
                                       (make-llm-test--action :kind 'verify :value "Done" :source '("test-4")))
                                 ;; Deliberately reversed source order: test-3 before test-1.
                                 :requirements '((key "RET" ("test-3"))
                                                 (key "C-x b" ("test-1")))))))
         (llm-test--decision-max-reviews 0))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) "nil"))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 (if (member "C-x b" executed)
                     (if (member "RET" executed)
                         "{\"selected-window\":{\"number\":0,\"buffer\":\"b\"},\"windows\":[{\"number\":0,\"buffer\":\"b\",\"lines\":[\"\"]}],\"minibuffer\":{\"active\":false}}"
                       "{\"selected-window\":{\"number\":null,\"buffer\":\" *Minibuf-1*\"},\"windows\":[{\"number\":0,\"buffer\":\"a\",\"lines\":[\"\"]}],\"minibuffer\":{\"active\":true,\"prompt\":\"Switch: \",\"input\":\"b\",\"input-length\":1}}")
                   "{\"selected-window\":{\"number\":0,\"buffer\":\"a\"},\"windows\":[{\"number\":0,\"buffer\":\"a\",\"lines\":[\"\"]}],\"minibuffer\":{\"active\":false}}")))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ action)
                 (push (llm-test--action-value action) executed)
                 "ok"))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-decide)
               (lambda (_ questions _ctx)
                 (cl-incf step)
                 (pcase step
                   (1 `((action . ,(make-llm-decision-choice :choice 'a0 :confidence 0.9))))
                   (2 (should-not (seq-some (lambda (q) (eq (llm-question-name q) 'verdict)) questions))
                      `((work . ,(make-llm-decision-bool :confidence 0.95))
                        (supported . ,(make-llm-decision-bool :confidence 0.95))
                        (contradicted . ,(make-llm-decision-bool :confidence 0.05))
                        (action . ,(make-llm-decision-choice :choice 'a0 :confidence 0.5))))
                   (3 `((confirmation . ,(make-llm-decision-bool :confidence 0.9))
                        (action . ,(make-llm-decision-choice :choice 'a0 :confidence 0.9))))
                   (4 `((work . ,(make-llm-decision-bool :confidence 0.95))
                        (supported . ,(make-llm-decision-bool :confidence 0.95))
                        (contradicted . ,(make-llm-decision-bool :confidence 0.05))
                        (action . ,(make-llm-decision-choice :choice 'stuck :confidence 0.1))))))))
      (let ((res (llm-test--run-decision-test
                  nil 'emacs "" "Press C-x b.\nVerify prompt.\nPress RET.\nVerify done." plan)))
        (should (llm-test-result-passed-p res))
        (should (equal (nreverse executed) '("C-x b" "RET")))))))

(ert-deftest llm-test-action-catalog-filters-context-and-focus ()
  "Applicable actions respect minibuffer, read-only, selection, and focus context."
  (let* ((buf-frame (copy-tree
                     '((selected-window (number . 0) (buffer . "body"))
                       (windows . [((number . 0) (buffer . "body") (read-only . nil))
                                   ((number . 1) (buffer . "*Menu*") (read-only . t))])
                       (minibuffer (active . nil)))))
         (mini-frame (copy-tree
                      '((selected-window (number . nil) (buffer . " *Minibuf-1*"))
                        (windows . [((number . 0) (buffer . "body"))])
                        (minibuffer (active . t) (prompt . "Name: ") (input . "")))))
         (ro-frame (copy-tree
                    '((selected-window (number . 0) (buffer . "*Menu*"))
                      (windows . [((number . 0) (buffer . "*Menu*") (read-only . t))])
                      (minibuffer (active . nil)))))
         (sel-frame (copy-tree
                     '((selected-window (number . 0) (buffer . "*Tasks*"))
                       (windows . [((number . 0) (buffer . "*Tasks*"))])
                       (selection-active . t)
                       (selection-controls (n . "next-slot") (RET . "accept-slot"))
                       (minibuffer (active . nil)))))
         (stage (list :actions
                      (list (make-llm-test--action :kind 'buffer-input :value "hi" :description "Type" :context "buffer")
                            (make-llm-test--action :kind 'minibuffer-input :value "reply" :description "Reply" :context "minibuffer")
                            (make-llm-test--action :kind 'key :value "n" :description "Next" :context "buffer")
                            (make-llm-test--action :kind 'key :value "x" :description "Other" :context "buffer")))))
    (cl-letf (((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil)))
      (let ((buf-cat (llm-test--action-catalog nil stage nil buf-frame))
            (mini-cat (llm-test--action-catalog nil stage nil mini-frame))
            (ro-cat (llm-test--action-catalog nil stage nil ro-frame))
            (sel-cat (llm-test--action-catalog nil stage nil sel-frame)))
        (should (seq-some (lambda (a) (eq (llm-test--action-kind a) 'buffer-input)) buf-cat))
        (should (seq-some (lambda (a) (and (eq (llm-test--action-kind a) 'focus-window)
                                           (equal (llm-test--action-buffer a) "*Menu*")))
                          buf-cat))
        (should-not (seq-some (lambda (a) (eq (llm-test--action-kind a) 'minibuffer-input)) buf-cat))
        (should (seq-some (lambda (a) (eq (llm-test--action-kind a) 'minibuffer-input)) mini-cat))
        (should-not (seq-some (lambda (a) (eq (llm-test--action-kind a) 'focus-window)) mini-cat))
        (should-not (seq-some (lambda (a) (eq (llm-test--action-kind a) 'buffer-input)) ro-cat))
        (should (seq-some (lambda (a) (equal (llm-test--action-value a) "n")) sel-cat))
        (should-not (seq-some (lambda (a) (equal (llm-test--action-value a) "x")) sel-cat))))))

(ert-deftest llm-test-confirmation-waits-for-appropriate-input ()
  "An unapproved RET confirmation is deferred to an alternative action."
  (let* ((executed nil) (calls 0)
         (plan (list :instructions "Confirm"
                     :stages
                     (list (list :goal "Enter title"
                                 :actions
                                 (list (make-llm-test--action :kind 'key :value "RET" :description "Confirm" :context "minibuffer")
                                       (make-llm-test--action :kind 'minibuffer-input :value "Title" :description "Type title" :context "minibuffer")
                                       (make-llm-test--action :kind 'verify :value "Saved" :source '("test-1")))
                                 :requirements nil))))
         (llm-test--decision-max-reviews 0))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) "nil"))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 (cond
                  ((member "RET" executed)
                   "{\"selected-window\":{\"number\":0,\"buffer\":\"b\"},\"windows\":[{\"number\":0,\"buffer\":\"b\",\"lines\":[\"Title\"]}],\"minibuffer\":{\"active\":false}}")
                  ((member "Title" executed)
                   "{\"selected-window\":{\"number\":null,\"buffer\":\" *Minibuf-1*\"},\"windows\":[{\"number\":0,\"buffer\":\"b\",\"lines\":[\"\"]}],\"minibuffer\":{\"active\":true,\"prompt\":\"Title: \",\"input\":\"Title\",\"input-length\":5}}")
                  (t
                   "{\"selected-window\":{\"number\":null,\"buffer\":\" *Minibuf-1*\"},\"windows\":[{\"number\":0,\"buffer\":\"b\",\"lines\":[\"\"]}],\"minibuffer\":{\"active\":true,\"prompt\":\"Title: \",\"input\":\"\",\"input-length\":0}}"))))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ action)
                 (push (llm-test--action-value action) executed)
                 "ok"))
              ((symbol-function 'llm-decide)
               (lambda (_ _questions _ctx)
                 (cl-incf calls)
                 (pcase calls
                   (1 `((confirmation . ,(make-llm-decision-bool :confidence 0.1))
                        (work . ,(make-llm-decision-bool :confidence 0.1))
                        (supported . ,(make-llm-decision-bool :confidence 0.1))
                        (contradicted . ,(make-llm-decision-bool :confidence 0.1))
                        (action . ,(make-llm-decision-choice :choice 'a0 :confidence 0.9))))
                   (2 `((action . ,(make-llm-decision-choice :choice 'a1 :confidence 0.9))))
                   (3 `((confirmation . ,(make-llm-decision-bool :confidence 0.6))
                        (work . ,(make-llm-decision-bool :confidence 0.1))
                        (supported . ,(make-llm-decision-bool :confidence 0.1))
                        (contradicted . ,(make-llm-decision-bool :confidence 0.1))
                        (action . ,(make-llm-decision-choice :choice 'a0 :confidence 0.9))))
                   (4 `((work . ,(make-llm-decision-bool :confidence 0.95))
                        (supported . ,(make-llm-decision-bool :confidence 0.95))
                        (contradicted . ,(make-llm-decision-bool :confidence 0.05))
                        (action . ,(make-llm-decision-choice :choice 'stuck :confidence 0.1))))))))
      (let ((res (llm-test--run-decision-test nil 'emacs "" "Enter title." plan)))
        (should (llm-test-result-passed-p res))
        (should (equal (nreverse executed) '("Title" "RET")))))))

(ert-deftest llm-test-progress-review-stop-terminates-with-evidence ()
  "A progress review returning stop terminates immediately with its evidence."
  (let* ((llm-test--review-after-actions 1)
         (llm-test--decision-max-reviews 1)
         (actions-run 0)
         (plan (list :instructions "Test stop"
                     :stages
                     (list (list :goal "Check"
                                 :actions
                                 (list (make-llm-test--action :kind 'key :value "C-n" :description "Move" :context "buffer")
                                       (make-llm-test--action :kind 'verify :value "False check" :source '("test-1")))
                                 :requirements nil)))))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) "nil"))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 (concat "{\"selected-window\":{\"number\":0,\"buffer\":\"b\"},"
                         "\"windows\":[{\"number\":0,\"buffer\":\"b\",\"lines\":[\"\"]}],"
                         "\"minibuffer\":{\"active\":false}}")))
              ((symbol-function 'llm-test--decision-act)
               (lambda (&rest _) (cl-incf actions-run) "ok"))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--planner-provider) (lambda (&rest _) 'fake-provider))
              ((symbol-function 'llm-test--review-decision-progress)
               (lambda (&rest _)
                 (list :status 'stop :evidence "Deliberately false check confirmed" :actions nil)))
              ((symbol-function 'llm-decide)
               (lambda (&rest _)
                 `((work . ,(make-llm-decision-bool :confidence 0.1))
                   (supported . ,(make-llm-decision-bool :confidence 0.1))
                   (contradicted . ,(make-llm-decision-bool :confidence 0.1))
                   (action . ,(make-llm-decision-choice :choice 'a0 :confidence 0.9))))))
      (let ((res (llm-test--run-decision-test nil 'emacs "" "Verify false." plan)))
        (should-not (llm-test-result-passed-p res))
        (should (= actions-run 1))
        (should (string-match-p "Deliberately false check confirmed"
                                (llm-test-result-reason res)))))))

(ert-deftest llm-test-progress-review-validation-and-fences ()
  "Progress review allows empty actions, strips fences, and rejects elisp."
  (let ((captured-schema nil))
    (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
              ((symbol-function 'llm-chat-async)
               (lambda (_provider prompt success _error &rest _)
                 (setq captured-schema (llm-chat-prompt-response-format prompt))
                 (funcall success
                        "```json\n{\"status\":\"complete-prerequisite\",\"evidence\":\"Done\",\"actions\":[]}\n```")
               nil)))
    (should-error (llm-test--review-decision-progress nil nil "ctx" nil '(:commands () :docs "")))
    (should (eq (plist-get (llm-test--review-decision-progress
                            nil nil "ctx" '(observed "Work") '(:commands () :docs ""))
                           :status)
                'complete-prerequisite))
    (let ((actions-schema (plist-get (plist-get captured-schema :properties) :actions)))
      (should-not (plist-member actions-schema :minItems))
      (should-not (plist-member actions-schema :maxItems)))))
  (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
            ((symbol-function 'llm-chat-async)
             (lambda (_provider _prompt success _error &rest _)
               (funcall success
                        "{\"status\":\"recover\",\"evidence\":\"Try eval\",\"actions\":[{\"kind\":\"command\",\"value\":\"eval-expression\",\"description\":\"Eval\",\"context\":\"buffer\"}]}")
               nil)))
    (should-error (llm-test--review-decision-progress nil nil "ctx" nil '(:commands ("text-mode") :docs "")))))

(ert-deftest llm-test-negative-assertion-fails-without-network-call ()
  "Contradicted negative assertion fails cleanly without external calls."
  (let* ((llm-test--decision-max-reviews 0)
         (plan (list :instructions "Mark done then check TODO"
                     :stages
                     (list (list :goal "Check still TODO"
                                 :actions
                                 (list (make-llm-test--action :kind 'verify :value "Still TODO" :source '("test-1")))
                                 :requirements nil)))))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) "nil"))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 (concat "{\"selected-window\":{\"number\":0,\"buffer\":\"b\"},"
                         "\"windows\":[{\"number\":0,\"buffer\":\"b\",\"lines\":[\"* DONE Write report\"]}],"
                         "\"minibuffer\":{\"active\":false}}")))
              ((symbol-function 'llm-test--review-decision-progress)
               (lambda (&rest _) (ert-fail "Should not invoke progress review")))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-decide)
               (lambda (&rest _)
                 `((work . ,(make-llm-decision-bool :confidence 0.95))
                   (supported . ,(make-llm-decision-bool :confidence 0.05))
                   (contradicted . ,(make-llm-decision-bool :confidence 0.95))
                   (action . ,(make-llm-decision-choice :choice 'stuck :confidence 0.1))))))
      (let ((res (llm-test--run-decision-test nil 'emacs "" "Verify TODO." plan)))
        (should-not (llm-test-result-passed-p res))
        (should (string-match-p "Observed contradiction" (llm-test-result-reason res)))))))

(ert-deftest llm-test-evidence-verdict-requires-support-without-contradiction ()
  "Boolean evidence yields verify/fail only when clear and uncontradicted."
  (should (eq (llm-decision-choice-choice
               (llm-test--evidence-verdict
                (make-llm-decision-bool :confidence 0.9)
                (make-llm-decision-bool :confidence 0.1)))
              'verify))
  (should (eq (llm-decision-choice-choice
               (llm-test--evidence-verdict
                (make-llm-decision-bool :confidence 0.1)
                (make-llm-decision-bool :confidence 0.9)))
              'fail))
  (should (eq (llm-decision-choice-choice
               (llm-test--evidence-verdict
                (make-llm-decision-bool :confidence 0.85)
                (make-llm-decision-bool :confidence 0.85)))
              'continue)))

(ert-deftest llm-test-history-bounds-snapshots-preserves-events ()
  "History compaction trims old visual snapshots while retaining action records."
  (let* ((llm-test--history-snapshot-budget 70)
         (history (list (concat "Milestone 2 observed visible state: " (make-string 20 ?b))
                        "Action (command text-mode) => ok"
                        (concat "Milestone 1 observed visible state: " (make-string 40 ?a))))
         (formatted (llm-test--history-context history)))
    (should (string-match-p "Action" formatted))
    (should (string-match-p "Milestone 2" formatted))
    (should-not (string-match-p "Milestone 1" formatted))))

(ert-deftest llm-test-wait-observes-without-reissuing-a-command ()
  "Wait actions pause for observation without touching Emacs commands."
  (let ((slept nil))
    (cl-letf (((symbol-function 'sit-for) (lambda (secs) (setq slept secs))))
      (should (string-match-p "Waited 3"
                              (llm-test--decision-act
                               nil (make-llm-test--action :kind 'wait :value 3 :description "Wait" :context "buffer"))))
      (should (= slept 3)))))

(ert-deftest llm-test-controller-results-ignore-ambient-print-limits ()
  "UI print settings must not truncate data crossing the controller boundary."
  (let ((file (make-temp-file "llm-test-print-result-"))
        (print-level 1) (print-length 1))
    (unwind-protect
        (progn
          (eval (read (llm-test--wrap-eval-with-tempfile
                       "'((one two three) (four five six))" file)) t)
          (should (equal (read (llm-test--read-eval-tempfile file))
                         '((one two three) (four five six)))))
      (delete-file file))))

(ert-deftest llm-test-native-command-events-credit-m-x-invocation ()
  "Credit the command selected through M-x while its own prompt is active."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           "(progn
              (defun llm-test-native-read ()
                (interactive) (insert (read-string \"Native: \")))
              (setq llm-test--record-command-events t
                    unread-command-events
                    (append (listify-key-sequence (kbd \"M-x\"))
                            (string-to-list \"llm-test-native-read\")
                            (listify-key-sequence (kbd \"RET\")))))")
          (sleep-for 0.5)
          (let ((frame (json-parse-string
                        (llm-test--decision-frame info) :object-type 'alist)))
            (should (alist-get 'active (alist-get 'minibuffer frame)))
            (should (llm-test--prerequisite-evidence-p
                     '(command "llm-test-native-read") frame nil))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-native-catalog-uses-selected-ui-buffer ()
  "Bindings come from the selected Org buffer and then the active minibuffer."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (switch-to-buffer \"native-catalog\") (org-mode))")
          (let ((bindings (llm-test--decision-key-actions info)))
            (should (equal (cdr (assoc "RET" bindings)) "org-return"))
            (should (seq-some (lambda (b) (equal (cdr b) "org-todo")) bindings))
            (should (assoc "C-x C-b" bindings))
            (should (assoc "C-h m" bindings)))
          (llm-test--eval-in-emacs
           info "(run-at-time 0 nil (lambda () (read-string \"Value: \")))")
          (sit-for 0.1)
          (let ((bindings (llm-test--decision-key-actions info)))
            (should (equal (cdr (assoc "RET" bindings)) "exit-minibuffer"))
            (should-not (seq-some (lambda (b) (equal (cdr b) "org-todo")) bindings))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-frame-includes-visible-line-prefixes ()
  "Display-only hierarchy indentation is visible without changing stored text."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (switch-to-buffer \"prefixes\")
                   (insert \"parent\\nchild\\n\")
                   (put-text-property 8 14 'line-prefix \"   \"))")
          (let* ((frame (json-parse-string (llm-test--decision-frame info)
                                           :object-type 'alist :array-type 'list))
                 (window (car (alist-get 'windows frame))))
            (should (member "   child\n" (append (alist-get 'lines window) nil)))
            (should (eq t (alist-get 'display-transformed window))))
          (should (equal "\"parent\\nchild\\n\""
                         (llm-test--eval-in-emacs
                          info "(with-current-buffer \"prefixes\" (buffer-substring-no-properties (point-min) (point-max)))"))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-frame-capture-handles-narrowed-buffer ()
  "Frame capture clamps window bounds cleanly when a buffer is narrowed."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn
                   (switch-to-buffer \"narrowed\")
                   (insert \"before-1\\nbefore-2\\nvisible-line\\nafter-1\\nafter-2\\n\")
                   (goto-char (point-min))
                   (search-forward \"visible-line\")
                   (narrow-to-region (line-beginning-position) (line-end-position)))")
          (let* ((frame (json-parse-string (llm-test--decision-frame info)
                                           :object-type 'alist :array-type 'list))
                 (window (car (alist-get 'windows frame)))
                 (pmin (alist-get 'point-min window))
                 (pmax (alist-get 'point-max window)))
            (should (equal (alist-get 'buffer window) "narrowed"))
            (should (<= pmin (alist-get 'visible-start window) pmax))
            (should (<= pmin (alist-get 'visible-end window) pmax))
            (should (equal (alist-get 'lines window) '("visible-line")))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-focus-selects-only-the-observed-live-window ()
  "Native focus skips *Warnings*, selects live targets, and rejects stale ones."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (switch-to-buffer \"*Warnings*\")
                   (set-window-buffer (split-window-right) (get-buffer-create \"first\"))
                   (set-window-buffer (split-window-below) (get-buffer-create \"second\")))")
          (let* ((frame (json-parse-string (llm-test--decision-frame info)
                                           :object-type 'alist :array-type 'list))
                 (wins (alist-get 'windows frame))
                 (second-win (seq-find (lambda (w) (equal (alist-get 'buffer w) "second")) wins)))
            (should-not (seq-some (lambda (w) (equal (alist-get 'buffer w) "*Warnings*")) wins))
            (should second-win)
            (llm-test--decision-act
             info (make-llm-test--action :kind 'focus-window
                                         :value (alist-get 'number second-win)
                                         :description "Select second" :context "window"
                                         :buffer "second"))
            (should (equal "\"second\"" (llm-test--eval-in-emacs
                                         info "(buffer-name (window-buffer))")))
            (llm-test--eval-in-emacs info "(delete-other-windows)")
            (should-error
             (llm-test--decision-act
              info (make-llm-test--action :kind 'focus-window :value 1
                                          :description "Stale" :context "window"
                                          :buffer "first")))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-buffer-input-uses-atomic-change-group ()
  "Typing more than 20 chars via buffer-input undoes in a single undo call."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (switch-to-buffer \"undo-test\") (text-mode))")
          (llm-test--decision-act
           info (make-llm-test--action :kind 'buffer-input
                                       :value "This is a single buffer input exceeding twenty characters."
                                       :description "Type long text" :context "buffer"))
          (llm-test--eval-in-emacs info "(with-current-buffer \"undo-test\" (undo))")
          (should (equal "\"\""
                         (llm-test--eval-in-emacs
                          info "(with-current-buffer \"undo-test\" (buffer-string))"))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-key-notation-canonicalizes-equivalent-events ()
  "Ordinary key names and C-m share RET; unrelated prefixes retain their meaning."
  (dolist (key '("Enter" "Return" "C-m" "RET"))
    (should (equal (llm-test--canonical-key key) "RET")))
  (should (equal (llm-test--canonical-key "M-0") "M-0")))

(ert-deftest llm-test-provider-from-elisp ()
  "Provider Elisp should evaluate to the constructed provider."
  (should (eq (llm-test--provider-from-elisp "(progn 'test-provider)")
              'test-provider)))

(ert-deftest llm-test-provider-from-elisp-trailing-data ()
  "Provider Elisp with trailing forms should signal an error."
  (should-error (llm-test--provider-from-elisp "'one 'two")))

(ert-deftest llm-test-provider-from-environment ()
  "The provider should be read from `LLM_TEST_PROVIDER_ELISP'."
  (let ((process-environment (copy-sequence process-environment)))
    (setenv llm-test-provider-elisp-environment-variable
            "(progn 'env-provider)")
    (should (eq (llm-test--provider-from-environment)
                'env-provider))))

(ert-deftest llm-test-provider-from-environment-invalid ()
  "Invalid provider Elisp in the environment should fail clearly."
  (let ((process-environment (copy-sequence process-environment)))
    (setenv llm-test-provider-elisp-environment-variable "(")
    (should-error (llm-test--provider-from-environment))))

(ert-deftest llm-test-resolve-provider-precedence ()
  "Explicit providers should override variable and environment fallback."
  (let ((process-environment (copy-sequence process-environment))
        (llm-test-provider 'configured-provider))
    (setenv llm-test-provider-elisp-environment-variable
            "(progn 'env-provider)")
    (should (eq (llm-test--resolve-provider 'explicit-provider)
                'explicit-provider))
    (should (eq (llm-test--resolve-provider)
                'configured-provider))))

(ert-deftest llm-test-resolve-provider-missing ()
  "Missing provider configuration should signal a clear error."
  (let ((process-environment (copy-sequence process-environment))
        (llm-test-provider nil))
    (setenv llm-test-provider-elisp-environment-variable nil)
    (should-error (llm-test--resolve-provider))))

(ert-deftest llm-test-parse-simple-yaml ()
  "Parsing a simple YAML spec should produce the correct group struct."
  (let ((group (llm-test--parse-yaml-string
                "group: my tests\nsetup: do setup\ntests:\n  - description: test one\n  - description: test two\n")))
    (should (equal (llm-test-group-name group) "my tests"))
    (should (equal (llm-test-group-setup group) "do setup"))
    (should (= (length (llm-test-group-tests group)) 2))
    (should (equal (llm-test-spec-description (nth 0 (llm-test-group-tests group)))
                   "test one"))
    (should (equal (llm-test-spec-description (nth 1 (llm-test-group-tests group)))
                   "test two"))))

(ert-deftest llm-test-parse-no-setup ()
  "A YAML spec without setup should default to an empty string."
  (let ((group (llm-test--parse-yaml-string
                "group: no setup\ntests:\n  - description: a test\n")))
    (should (equal (llm-test-group-setup group) ""))
    (should (= (length (llm-test-group-tests group)) 1))))

(ert-deftest llm-test-parse-missing-group ()
  "Parsing YAML without a group key should signal an error."
  (should-error (llm-test--parse-yaml-string
                 "tests:\n  - description: orphan test\n")))

(ert-deftest llm-test-parse-missing-tests ()
  "Parsing YAML without tests should signal an error."
  (should-error (llm-test--parse-yaml-string
                 "group: empty\n")))

(ert-deftest llm-test-parse-file ()
  "Parsing a YAML file from disk should work."
  (let ((file (expand-file-name "testscripts/auto-fill-tests.yaml"
                                (file-name-directory (locate-library "llm-test")))))
    (let ((group (llm-test--parse-yaml-file file)))
      (should (equal (llm-test-group-name group) "auto-fill mode"))
      (should (= (length (llm-test-group-tests group)) 2)))))

(ert-deftest llm-test-load-directory ()
  "Loading a directory should find all YAML files."
  (let ((groups (llm-test-load-directory
                 (llm-test-test--testscripts-directory))))
    (should (= (length groups)
               (length (directory-files
                        (llm-test-test--testscripts-directory)
                        nil "\\.yaml\\'"))))))

;;; Slugify tests

(ert-deftest llm-test-parse-expected-failure ()
  "Parsing YAML with expected-failure should work."
  (let ((groups (llm-test--parse-yaml-string
                 "group: test\ntests:\n  - description: fail\n    expected-failure: true\n  - description: pass\n")))
    (should (llm-test-spec-expected-failure (nth 0 (llm-test-group-tests groups))))
    (should-not (llm-test-spec-expected-failure (nth 1 (llm-test-group-tests groups))))))

(ert-deftest llm-test-log-to-messages ()
  "Logging with llm-test-debug = t should call message."
  (let ((llm-test-debug t)
        (messages nil))
    (cl-letf (((symbol-function 'message)
               (lambda (format-string &rest args)
                 (push (apply #'format format-string args) messages))))
      (llm-test--log "hello %s" "world")
      (should (cl-some (lambda (m) (string-match-p "llm-test: \\[\\+[0-9.]+s\\] hello world" m))
                       messages)))))

(ert-deftest llm-test-log-to-file ()
  "Logging with llm-test--current-debug-file should write to file."
  (let ((temp-file (make-temp-file "llm-test-test-log-")))
    (unwind-protect
        (let ((llm-test--current-debug-file temp-file))
          (llm-test--log "hello %s" "file")
          (with-temp-buffer
            (insert-file-contents temp-file)
            (should (string-match-p "hello file\n" (buffer-string)))))
      (delete-file temp-file))))

(ert-deftest llm-test-resolve-debug-env ()
  "Resolving debug should check the environment."
  (let ((llm-test-debug nil)
        (llm-test-debug-environment-variable "LLM_TEST_DEBUG_TEST"))
    (setenv "LLM_TEST_DEBUG_TEST" "file")
    (should (eq (llm-test--resolve-debug) 'file))
    (setenv "LLM_TEST_DEBUG_TEST" "1")
    (should (eq (llm-test--resolve-debug) t))
    (setenv "LLM_TEST_DEBUG_TEST" nil)
    (should-not (llm-test--resolve-debug))))

(ert-deftest llm-test-slugify ()
  "Slugify should produce clean symbol names."
  (should (eq (llm-test--slugify "auto-fill mode") 'auto-fill-mode))
  (should (eq (llm-test--slugify "Basic Editing!") 'basic-editing-)))

;;; ERT registration tests

(ert-deftest llm-test-register-creates-ert-tests ()
  "Registering tests from a directory should create ERT test symbols."
  (should (ert-test-boundp 'llm-test/auto-fill-mode/1))
  (should (ert-test-boundp 'llm-test/auto-fill-mode/2))
  (should (ert-test-boundp 'llm-test/basic-editing/1))
  (should (ert-test-boundp 'llm-test/basic-editing/2))
  (should (ert-test-boundp 'llm-test/fido-mode-completion/1))
  (should (ert-test-boundp 'llm-test/fido-mode-completion/2))
  (should (ert-test-boundp 'llm-test/visual-line-mode/1)))

;;; Subprocess control tests

(ert-deftest llm-test-emacs-subprocess-eval ()
  "Starting a fresh Emacs and evaluating elisp should work."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (should (equal (llm-test--eval-in-emacs info "(+ 1 2)") "3"))
          (should (equal (llm-test--eval-in-emacs info "(+ 10 20)") "30")))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-emacs-subprocess-isolation ()
  "The test Emacs should be a clean -Q instance without user config."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        ;; In emacs -Q, user-init-file should be nil
        (should (equal (llm-test--eval-in-emacs info "user-init-file") "nil"))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents ()
  "Window-start/window-end should return only visible content in the frame."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          ;; Insert 100 lines into a buffer — more than the 40-line frame.
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-visible*\")"
                   "  (dotimes (i 100)"
                   "    (insert (format \"line %d\\n\" i)))"
                   "  (goto-char (point-min)))"))
          ;; The total buffer has 100 lines, but the window shows ~40.
          (let ((total-lines
                 (string-to-number
                  (llm-test--eval-in-emacs
                   info
                   "(with-current-buffer \"*test-visible*\" (count-lines (point-min) (point-max)))")))
                (visible (llm-test-test--selected-window-contents info)))
            (should (= total-lines 100))
            ;; Visible content should be non-empty and no longer than the buffer.
            (should visible)
            (should (> (length visible) 0))
            (should (<= (length (split-string visible "\n" t)) 100))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-include-overlay-after-string ()
  "Overlay after-strings should appear in captured visible contents."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-overlay-after*\")"
                   "  (erase-buffer)"
                   "  (insert \"alpha\\nbeta\")"
                   "  (goto-char (point-min))"
                   "  (forward-line 1)"
                   "  (let ((ov (make-overlay (point) (point))))"
                   "    (overlay-put ov 'after-string \"\\n>> placeholder\"))"
                   "  (goto-char (point-min)))"))
          (let ((visible (llm-test-test--selected-window-contents info)))
            (should (string-match-p "alpha" visible))
            (should (string-match-p ">> placeholder" visible))
            (should (string-match-p "beta" visible))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-include-overlay-display-string ()
  "Overlay display strings should appear in captured visible contents."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-overlay-display*\")"
                   "  (erase-buffer)"
                   "  (insert \"alpha beta\")"
                   "  (let ((ov (make-overlay (point-min) (+ (point-min) 5))))"
                   "    (overlay-put ov 'display \"[shown]\"))"
                   "  (goto-char (point-min)))"))
          (let ((visible (llm-test-test--selected-window-contents info)))
            (should (string-match-p "\\[shown\\]" visible))
            (should (string-match-p "beta" visible))
            (should-not (string-match-p "alpha" visible))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-include-overlay-display-placeholder ()
  "Non-string overlay display specs should use a display placeholder."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-overlay-display-placeholder*\")"
                   "  (erase-buffer)"
                   "  (insert \"alpha beta\")"
                   "  (let ((ov (make-overlay (point-min) (+ (point-min) 5))))"
                   "    (overlay-put ov 'display '(space :width 3)))"
                   "  (goto-char (point-min)))"))
          (let ((visible (llm-test-test--selected-window-contents info)))
            (should (string-match-p "\\[display\\]" visible))
            (should (string-match-p "beta" visible))
            (should-not (string-match-p "alpha" visible))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-include-display-text-property ()
  "Display text properties should replace the underlying buffer text."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-display-text-property*\")"
                   "  (erase-buffer)"
                   "  (insert \"alpha beta\")"
                   "  (put-text-property (point-min) (+ (point-min) 5) 'display \"[shown]\")"
                   "  (goto-char (point-min)))"))
          (let ((visible (llm-test-test--selected-window-contents info)))
            (should (string-match-p "\\[shown\\]" visible))
            (should (string-match-p "beta" visible))
            (should-not (string-match-p "alpha" visible))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-keep-adjacent-display-text-runs ()
  "Adjacent identical display text-property runs should not collapse together."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-adjacent-display-runs*\")"
                   "  (erase-buffer)"
                   "  (insert \"ab\")"
                   "  (put-text-property (point-min) (1+ (point-min)) 'display \"[shown]\")"
                   "  (put-text-property (1+ (point-min)) (+ (point-min) 2) 'display \"[shown]\")"
                   "  (goto-char (point-min)))"))
          (should (equal (llm-test-test--selected-window-contents info)
                         "[shown][shown]")))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-keep-adjacent-display-placeholders ()
  "Adjacent non-string display text-property runs should not collapse."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-adjacent-display-placeholders*\")"
                   "  (erase-buffer)"
                   "  (insert \"ab\")"
                   "  (put-text-property (point-min) (1+ (point-min)) 'display '(space :width 2))"
                   "  (put-text-property (1+ (point-min)) (+ (point-min) 2) 'display '(space :width 3))"
                   "  (goto-char (point-min)))"))
          (should (equal (llm-test-test--selected-window-contents info)
                         "[display][display]")))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-include-after-string-between-displays ()
  "Display transitions should keep after-strings at the handoff boundary."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-display-after-transition*\")"
                   "  (erase-buffer)"
                   "  (insert \"abcdefghij\")"
                   "  (let ((outer (make-overlay (point-min) (+ (point-min) 10)))"
                   "        (inner (make-overlay (+ (point-min) 4) (+ (point-min) 6))))"
                   "    (overlay-put outer 'display \"[outer]\")"
                   "    (overlay-put inner 'display \"[inner]\")"
                   "    (overlay-put inner 'after-string \"!\"))"
                   "  (goto-char (point-min)))"))
          (should (equal (llm-test-test--selected-window-contents info)
                         "[outer][inner]![outer]")))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-handle-same-start-overlays ()
  "More nested same-start display overlays should win first."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-same-start-display*\")"
                   "  (erase-buffer)"
                   "  (insert \"abcdefghij\")"
                   "  (let ((outer (make-overlay (point-min) (+ (point-min) 10)))"
                   "        (inner (make-overlay (point-min) (+ (point-min) 5))))"
                   "    (overlay-put outer 'display \"[outer]\")"
                   "    (overlay-put inner 'display \"[inner]\"))"
                   "  (goto-char (point-min)))"))
          (should (equal (llm-test-test--selected-window-contents info)
                         "[inner][outer]")))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-visible-buffer-contents-handle-same-end-overlays ()
  "More nested same-end display overlays should win last."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info
           (concat "(progn"
                   "  (switch-to-buffer \"*test-same-end-display*\")"
                   "  (erase-buffer)"
                   "  (insert \"abcdefghij\")"
                   "  (let ((outer (make-overlay (point-min) (+ (point-min) 10)))"
                   "        (inner (make-overlay (+ (point-min) 5) (+ (point-min) 10))))"
                   "    (overlay-put outer 'display \"[outer]\")"
                   "    (overlay-put inner 'display \"[inner]\"))"
                   "  (goto-char (point-min)))"))
          (should (equal (llm-test-test--selected-window-contents info)
                         "[outer][inner]")))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-selected-window-prefers-json-true ()
  "Selected-window lookup should find the window matching selected-window number."
  (let* ((state (json-parse-string
                 (concat "{\"selected-window\":{\"number\":1,\"buffer\":\"B\"},"
                         "\"windows\":["
                         "{\"number\":0,\"buffer\":\"A\",\"lines\":[\"first\"]},"
                         "{\"number\":1,\"buffer\":\"B\",\"lines\":[\"second\"]}"
                         "]}")
                 :object-type 'alist
                 :array-type 'list))
         (selected (llm-test-test--selected-window state)))
    (should (equal (alist-get "buffer" selected nil nil #'string=)
                   "B"))))

(ert-deftest llm-test-chat-command-rejects-evaluation ()
  "Async run-command tool rejects evaluation and shell commands via callback."
  (let* ((tools (llm-test--make-tools nil (list nil)))
         (command (seq-find (lambda (tool)
                              (equal (llm-tool-name tool) "run-command")) tools)))
    (dolist (name '("eval-expression" "pp-eval-expression" "ielm" "load-file"
                    "shell-command" "switch-to-buffer) (eval-buffer"))
      (let ((reply nil))
        (funcall (llm-tool-function command) (lambda (r) (setq reply r)) name)
        (should (and (stringp reply) (string-prefix-p "ERROR:" reply)))))
    (should (llm-test--user-command-p "org-todo"))))

(ert-deftest llm-test-planner-rejects-unbound-key ()
  "Unbound route keys are dropped; non-verbatim unbound required keys fail,
while verbatim YAML key requirements are deferred to runtime validation."
  (cl-letf (((symbol-function 'llm-capabilities)
             (lambda (_) '(json-response)))
            ((symbol-function 'llm-test--planning-reference)
             (lambda (&rest _) '(:modes nil :commands ("next-line") :keys ("C-n") :docs "")))
            ((symbol-function 'llm-chat-async)
             (lambda (_provider _prompt success _error)
               (funcall success
                        "{\"instructions\":\"Move\",\"stages\":[{\"goal\":\"Moved\",\"actions\":[{\"kind\":\"key\",\"value\":\"C-c C-z\",\"description\":\"Move\",\"optional\":false,\"context\":\"buffer\"}],\"checks\":[{\"text\":\"Moved\",\"source\":[\"test-1\"]}],\"requirements\":[]}]}")
               nil)))
    (let* ((plan (llm-test--plan-decision-actions nil "" "Move." t))
           (actions (plist-get (car (plist-get plan :stages)) :actions)))
      (should (= (length actions) 1))
      (should (eq (llm-test--action-kind (car actions)) 'verify))))
  ;; Non-verbatim unbound required key fails planning validation.
  (cl-letf (((symbol-function 'llm-capabilities)
             (lambda (_) '(json-response)))
            ((symbol-function 'llm-test--planning-reference)
             (lambda (&rest _) '(:modes nil :commands ("next-line") :keys ("C-n") :docs "")))
            ((symbol-function 'llm-chat-async)
             (lambda (_provider _prompt success _error)
               (funcall success
                        "{\"instructions\":\"Move\",\"stages\":[{\"goal\":\"Moved\",\"actions\":[],\"checks\":[{\"text\":\"Moved\",\"source\":[\"test-1\"]}],\"requirements\":[{\"kind\":\"key\",\"value\":\"C-c C-z\",\"source\":[\"test-1\"]}]}]}")
               nil)))
    (should-error (llm-test--plan-decision-actions nil "" "Move down." t)))
  ;; Verbatim YAML required key (and matching route action) is accepted even if
  ;; only bound later at runtime by a package minor mode.
  (cl-letf (((symbol-function 'llm-capabilities)
             (lambda (_) '(json-response)))
            ((symbol-function 'llm-test--planning-reference)
             (lambda (&rest _) '(:modes nil :commands ("next-line") :keys ("C-n") :docs "")))
            ((symbol-function 'llm-chat-async)
             (lambda (_provider _prompt success _error)
               (funcall success
                        "{\"instructions\":\"Save\",\"stages\":[{\"goal\":\"Saved\",\"actions\":[{\"kind\":\"key\",\"value\":\"C-c C-c\",\"description\":\"Finalize\",\"optional\":false,\"context\":\"buffer\"}],\"checks\":[{\"text\":\"Saved\",\"source\":[\"test-1\"]}],\"requirements\":[{\"kind\":\"key\",\"value\":\"C-c C-c\",\"source\":[\"test-1\"]}]}]}")
               nil)))
    (let* ((plan (llm-test--plan-decision-actions nil "" "Press C-c C-c to save." t))
           (actions (plist-get (car (plist-get plan :stages)) :actions)))
      (should (= (length actions) 2))
      (should (equal (llm-test--action-value (car actions)) "C-c C-c")))))

(ert-deftest llm-test-minibuffer-input-preserves-literal-text ()
  "Completion keys must not consume spaces or punctuation in literal input."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (setq kill-ring '(\"original\"))
                  (run-at-time 0 nil (lambda ()
                    (completing-read \"Value: \" nil))))")
          (sit-for 0.1)
          (llm-test--decision-act info (make-llm-test--action :kind 'minibuffer-input :value "foo bar?" :description "Reply" :context "minibuffer"))
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist)))
            (should (equal (alist-get 'input (alist-get 'minibuffer frame))
                           "foo bar?")))
          (should (equal (read (llm-test--eval-in-emacs info "kill-ring"))
                         '("original"))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-frame-highlights-distinguish-display-changes ()
  "A face marks visible text without claiming that replacement text is raw."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (switch-to-buffer \"highlight\")
                   (insert \"alpha red omega\")
                   (setq llm-test-test-overlay (make-overlay 7 10))
                   (overlay-put llm-test-test-overlay 'face 'query-replace))")
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist
                                          :false-object nil))
                 (window (aref (alist-get 'windows frame) 0))
                 (highlight (aref (alist-get 'highlights window) 0)))
            (should-not (alist-get 'display-transformed window))
            (should (equal (alist-get 'text highlight) "red")))
          (llm-test--eval-in-emacs
           info "(overlay-put llm-test-test-overlay 'display \"blue\")")
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist))
                 (window (aref (alist-get 'windows frame) 0)))
            (should (alist-get 'display-transformed window))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-frame-distinguishes-timed-input-polling ()
  "Anonymous timed polling cannot present a stale message as a key question."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(run-at-time 0 nil (lambda ()
                   (message \"Old status\") (read-event nil nil 0.5)))")
          (sit-for 0.1)
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist
                                          :null-object nil)))
            (should-not (alist-get 'input-request frame))
            (should (= (alist-get 'pending-display frame) 0.5))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-frame-observes-single-key-prompt ()
  "A pending echo-area key question is visible without a minibuffer."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(run-at-time 0 nil (lambda ()
                   (message \"Choose a or b\") (read-event)))")
          (sit-for 0.1)
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist))
                 (request (alist-get 'input-request frame)))
            (should (equal (alist-get 'kind request) "key"))
            (should (equal (alist-get 'prompt request) "Choose a or b")))
          (llm-test--decision-act info (make-llm-test--action :kind 'key :value "a" :description "Answer" :context "key-prompt"))
          (sit-for 0.1)
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist
                                          :null-object nil)))
            (should-not (alist-get 'input-request frame))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-frame-key-routing-uses-selected-buffer ()
  "Report local mode bindings rather than the server evaluation buffer's map."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (switch-to-buffer \"routing\") (org-mode)
                        (setq llm-test--observed-keys '(\"C-c C-t\")))")
          (let* ((state (read (llm-test--eval-in-emacs
                              info llm-test--frame-state-elisp)))
                 (frame (json-parse-string state :object-type 'alist)))
            (should (equal (alist-get 'C-c\ C-t
                                      (alist-get 'key-bindings frame))
                           "org-todo"))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-chat-tools-exclude-elisp ()
  "Chat tools cannot request Lisp evaluation."
  (let ((tools (llm-test--make-tools nil (list nil))))
    (should-not (seq-find (lambda (tool)
                            (equal (llm-tool-name tool) "eval-elisp"))
                          tools))
    (should (seq-find (lambda (tool)
			(equal (llm-tool-name tool) "run-command")) tools))))

(ert-deftest llm-test-wrap-tool-fn-preserves-full-frame-state ()
  "Tool wrapping truncates raw tool output without cutting off Frame state JSON."
  (let* ((llm-test-max-tool-result-length 20)
         (long-frame (concat "{\"windows\":[],\"pad\":\"" (make-string 80 ?x)
                             "\",\"minibuffer\":{\"active\":true}}"))
         (wrapped (llm-test--wrap-tool-fn
                   "test-tool"
                   (lambda (cb) (funcall cb (make-string 50 ?a)))
                   'emacs))
         (received nil))
    (cl-letf (((symbol-function 'llm-test--capture-frame-state-async)
               (lambda (_) (futur-done long-frame))))
      (funcall wrapped (lambda (res) (setq received res)))
      (let ((deadline (+ (float-time) 2.0)))
        (while (and (not received) (< (float-time) deadline))
          (sit-for 0.05))))
    (should (string-match-p "\\[truncated\\]" received))
    (should (string-suffix-p (concat "Frame state:\n" long-frame) received))))

(ert-deftest llm-test-run-test-async-nudges-when-no-tool-called ()
  "When the LLM replies with text and no tool calls, nudge it with a user turn."
  (let* ((prompt (llm-make-chat-prompt "Run the test"))
         (calls 0)
         (seen-roles nil)
         (final nil))
    (cl-letf (((symbol-function 'llm-chat-async)
               (lambda (_provider p on-success _on-error &optional _multi)
                 (cl-incf calls)
                 (push (llm-chat-prompt-interaction-role
                        (car (last (llm-chat-prompt-interactions p))))
                       seen-roles)
                 (if (= calls 1)
                     (progn
                       (llm-chat-prompt-append-response p "Looks done." 'assistant)
                       (funcall on-success '(:text "Looks done.")))
                   (funcall on-success
                            '(:tool-results (("pass-test" . "PASS: ok"))))))))
      (llm-test--run-test-async nil prompt 1 (list nil)
                                (lambda (res) (setq final res))))
    (should (= calls 2))
    (should (equal (nreverse seen-roles) '(user user)))
    (should (llm-test-result-passed-p final))))

(ert-deftest llm-test-type-text-uses-atomic-change-group ()
  "Chat tool `type-text' groups long buffer insertions into one undo step."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (let* ((tools (llm-test--make-tools info (list nil)))
               (type-tool (seq-find (lambda (tool)
                                      (equal (llm-tool-name tool) "type-text"))
                                    tools))
               (done nil))
          (llm-test--eval-in-emacs
           info "(progn (switch-to-buffer \"undo-chat\") (text-mode))")
          (funcall (llm-tool-function type-tool)
                   (lambda (_) (setq done t))
                   "This sentence is longer than twenty characters for undo.")
          (let ((deadline (+ (float-time) 5.0)))
            (while (and (not done) (< (float-time) deadline))
              (accept-process-output nil 0.05)))
          (should done)
          (llm-test--eval-in-emacs
           info "(with-current-buffer \"undo-chat\" (call-interactively 'undo))")
          (should (equal "\"\""
                         (llm-test--eval-in-emacs
                          info "(with-current-buffer \"undo-chat\" (buffer-string))"))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-paste-minibuffer-text-handles-ido-mode ()
  "Pasting text into an active `ido-mode' minibuffer narrows matches cleanly."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn
                   (get-buffer-create \"orchard-alpha\")
                   (get-buffer-create \"orchard-beta\")
                   (switch-to-buffer \"orchard-beta\")
                   (ido-mode 1)
                   (run-at-time 0 nil (lambda () (call-interactively 'ido-switch-buffer))))")
          (sleep-for 0.3)
          (llm-test--eval-in-emacs
           info "(llm-test--paste-minibuffer-text \"alpha\")")
          (sleep-for 0.2)
          (let ((contents (llm-test--eval-in-emacs
                           info "(with-current-buffer (window-buffer (active-minibuffer-window))
                                   (minibuffer-contents-no-properties))")))
            (should (string-match-p "orchard-alpha" contents))
            (should-not (string-match-p "No match" contents)))
          (llm-test--eval-in-emacs
           info "(setq unread-command-events (listify-key-sequence (kbd \"RET\")))")
          (sleep-for 0.2)
          (should (equal "\"orchard-alpha\""
                         (llm-test--eval-in-emacs
                          info "(buffer-name (window-buffer (selected-window)))"))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-suggestions-accumulate ()
  "The suggest-improvement tool should accumulate suggestions."
  (let* ((suggestions (list nil))
         (tools (llm-test--make-tools
                 '(:server-name "x" :socket-dir "/tmp")
                 suggestions))
         (tool (seq-find (lambda (tool) (equal (llm-tool-name tool) "suggest-improvement"))
                         tools)))
    (should tool)
    ;; Async tools take a callback as the first argument.
    (funcall (llm-tool-function tool) #'ignore "suggestion one")
    (funcall (llm-tool-function tool) #'ignore "suggestion two")
    (should (equal (cdr suggestions) '("suggestion one" "suggestion two")))))

(ert-deftest llm-test-send-keys-nonblocking ()
  "send-keys via unread-command-events should handle prompting commands."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          ;; Set up a buffer with a command that calls completing-read.
          (llm-test--eval-in-emacs
           info
           "(progn
              (switch-to-buffer \"test-nb\")
              (local-set-key (kbd \"q\")
                (lambda () (interactive)
                  (insert (completing-read \"Pick: \" '(\"alpha\" \"beta\"))))))")
          ;; Queue "q" via unread-command-events — returns immediately.
          (let ((result (llm-test--eval-in-emacs
                         info
                         "(progn
                            (setq unread-command-events
                                  (append unread-command-events
                                          (listify-key-sequence (kbd \"q\"))))
                            \"keys queued\")")))
            (should (equal result "\"keys queued\""))
            ;; The daemon command loop processes "q", entering completing-read.
            (sleep-for 1.0)
            ;; The minibuffer should now be active with the prompt.
            (let ((mb (llm-test--eval-in-emacs
                       info
                       "(if (active-minibuffer-window)
                            \"minibuffer-active\"
                          \"no-minibuffer\")")))
              (should (equal mb "\"minibuffer-active\"")))
            ;; Feed the response into the active prompt.
            (llm-test--eval-in-emacs
             info
             "(setq unread-command-events
                    (append unread-command-events
                            (listify-key-sequence (kbd \"a l p h a RET\"))))")
            ;; Wait for completing-read to consume the events.
            (sleep-for 1.0)
            ;; The buffer should now contain "alpha".
            (let ((contents (llm-test--eval-in-emacs
                             info
                             "(with-current-buffer \"test-nb\"
                                (buffer-string))")))
              (should (equal contents "\"alpha\"")))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-report-result-pass ()
  "A passing result with no suggestions should not signal."
  (let ((result (make-llm-test-result :passed-p t :reason "ok"
                                      :suggestions nil)))
    ;; Should not error.
    (llm-test--report-result result)))

(ert-deftest llm-test-report-result-fail ()
  "A failing result should call ert-fail."
  (let ((result (make-llm-test-result :passed-p nil :reason "bad"
                                      :suggestions nil)))
    (should-error (llm-test--report-result result) :type 'ert-test-failed)))

(ert-deftest llm-test-report-result-warnings-as-errors ()
  "With warnings-as-errors, suggestions on a pass should fail."
  (let ((llm-test-warnings-as-errors t)
        (result (make-llm-test-result :passed-p t :reason "ok"
                                      :suggestions '("fix this"))))
    (should-error (llm-test--report-result result) :type 'ert-test-failed)))

(ert-deftest llm-test-report-result-suggestions-no-error ()
  "Without warnings-as-errors, suggestions on a pass should not fail."
  (let ((llm-test-warnings-as-errors nil)
        (result (make-llm-test-result :passed-p t :reason "ok"
                                      :suggestions '("fix this"))))
    ;; Should not error.
    (llm-test--report-result result)))

(ert-deftest llm-test-planner-retries-with-previous-draft-and-defect ()
  "Planner retries in-conversation with its raw draft and exact defect."
  (let* ((bad-draft
          "{\"instructions\":\"Edit\",\"stages\":[{\"goal\":\"Done\",\"actions\":[{\"kind\":\"command\",\"value\":\"text-mode\",\"description\":\"Enable text-mode\",\"optional\":false,\"context\":\"buffer\"}],\"checks\":[],\"requirements\":[]}]}")
         (good-draft
          "{\"instructions\":\"Edit\",\"stages\":[{\"goal\":\"Done\",\"actions\":[{\"kind\":\"command\",\"value\":\"text-mode\",\"description\":\"Enable text-mode\",\"optional\":false,\"context\":\"buffer\"}],\"checks\":[{\"text\":\"Result visible\",\"source\":[\"test-1\"]}],\"requirements\":[]}]}")
         (calls 0)
         (retry-interactions nil))
    (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
              ((symbol-function 'llm-chat-async)
               (lambda (_provider prompt success _error &rest _)
                 (cl-incf calls)
                 (if (= calls 1)
                     (funcall success bad-draft)
                   (setq retry-interactions
                         (mapcar (lambda (i)
                                   (cons (llm-chat-prompt-interaction-role i)
                                         (llm-chat-prompt-interaction-content i)))
                                 (llm-chat-prompt-interactions prompt)))
                   (funcall success good-draft))
                 nil)))
      (let ((plan (llm-test--plan-decision-actions
                   nil "Enable text-mode." "Verify result visible.")))
        (should (= calls 2))
        (should (= (length retry-interactions) 3))
        (should (eq (car (nth 0 retry-interactions)) 'user))
        (should (equal (nth 1 retry-interactions) (cons 'assistant bad-draft)))
        (should (eq (car (nth 2 retry-interactions)) 'user))
        (should (string-match-p "at least one verification check"
                                (cdr (nth 2 retry-interactions))))
        (should (equal (plist-get plan :instructions) "Edit"))))))

(ert-deftest llm-test-planner-retries-after-audit-failure-with-context ()
  "Planner audit failure feeds back into the same multi-turn conversation."
  (let* ((draft-1
          "{\"instructions\":\"Draft 1\",\"stages\":[{\"goal\":\"Done\",\"actions\":[],\"checks\":[{\"text\":\"Result\",\"source\":[\"test-1\"]}],\"requirements\":[]}]}")
         (draft-2
          "{\"instructions\":\"Draft 2\",\"stages\":[{\"goal\":\"Done\",\"actions\":[{\"kind\":\"buffer-input\",\"value\":\"ok\",\"description\":\"Type ok\",\"optional\":false,\"context\":\"buffer\"}],\"checks\":[{\"text\":\"Result\",\"source\":[\"test-1\"]}],\"requirements\":[]}]}")
         (calls 0)
         (audit-calls 0)
         (retry-interactions nil))
    (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
              ((symbol-function 'llm-chat-async)
               (lambda (_provider prompt success _error &rest _)
                 (cl-incf calls)
                 (if (= calls 1)
                     (funcall success draft-1)
                   (setq retry-interactions
                         (mapcar (lambda (i)
                                   (cons (llm-chat-prompt-interaction-role i)
                                         (llm-chat-prompt-interaction-content i)))
                                 (llm-chat-prompt-interactions prompt)))
                   (funcall success draft-2))
                 nil))
              ((symbol-function 'llm-test--audit-action-plan)
               (lambda (_provider _setup _test _plan)
                 (cl-incf audit-calls)
                 (when (= audit-calls 1)
                   "coverage: Include every required setup step, operation, prompt confirmation, and assertion"))))
      (let ((plan (llm-test--plan-decision-actions
                   nil "" "Type ok and verify result." nil 'audit-provider)))
        (should (= calls 2))
        (should (= audit-calls 2))
        (should (equal (nth 1 retry-interactions) (cons 'assistant draft-1)))
        (should (string-match-p "Plan audit failed: coverage:"
                                (cdr (nth 2 retry-interactions))))
        (should (equal (plist-get plan :instructions) "Draft 2"))))))

(ert-deftest llm-test-catalog-extension-retries-with-rejection-reasons ()
  "Catalog extension retries with the exact reasons previous proposals failed."
  (let* ((bad-reply
          "{\"actions\":[{\"kind\":\"command\",\"value\":\"no-such-cmd\",\"description\":\"Bad\",\"context\":\"buffer\"}]}")
         (good-reply
          "{\"actions\":[{\"kind\":\"command\",\"value\":\"text-mode\",\"description\":\"Enable text-mode\",\"context\":\"buffer\"}]}")
         (calls 0)
         (retry-interactions nil))
    (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
              ((symbol-function 'llm-chat-async)
               (lambda (_provider prompt success _error &rest _)
                 (cl-incf calls)
                 (if (= calls 1)
                     (funcall success bad-reply)
                   (setq retry-interactions
                         (mapcar (lambda (i)
                                   (cons (llm-chat-prompt-interaction-role i)
                                         (llm-chat-prompt-interaction-content i)))
                                 (llm-chat-prompt-interactions prompt)))
                   (funcall success good-reply))
                 nil)))
      (let ((actions (llm-test--extend-decision-catalog
                      nil nil "Context" '(:commands ("text-mode") :docs ""))))
        (should (= calls 2))
        (should (= (length actions) 1))
        (should (eq (llm-test--action-value (car actions)) 'text-mode))
        (should (equal (nth 1 retry-interactions) (cons 'assistant bad-reply)))
        (should (string-match-p "Unknown command: no-such-cmd"
                                (cdr (nth 2 retry-interactions))))))))

(ert-deftest llm-test-progress-review-retries-with-contract-feedback ()
  "Progress review retries in-conversation when a contract rule is violated."
  (let* ((bad-reply
          "{\"status\":\"complete-prerequisite\",\"evidence\":\"Done\",\"actions\":[]}")
         (good-reply
          "{\"status\":\"reconsider\",\"evidence\":\"Work complete\",\"actions\":[]}")
         (calls 0)
         (retry-interactions nil))
    (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
              ((symbol-function 'llm-chat-async)
               (lambda (_provider prompt success _error &rest _)
                 (cl-incf calls)
                 (if (= calls 1)
                     (funcall success bad-reply)
                   (setq retry-interactions
                         (mapcar (lambda (i)
                                   (cons (llm-chat-prompt-interaction-role i)
                                         (llm-chat-prompt-interaction-content i)))
                                 (llm-chat-prompt-interactions prompt)))
                   (funcall success good-reply))
                 nil)))
      (let ((review (llm-test--review-decision-progress
                     nil nil "Context" nil '(:commands () :docs ""))))
        (should (= calls 2))
        (should (eq (plist-get review :status) 'reconsider))
        (should (equal (nth 1 retry-interactions) (cons 'assistant bad-reply)))
        (should (string-match-p "complete-prerequisite"
                                (cdr (nth 2 retry-interactions))))))))

(ert-deftest llm-test-json-retry-handles-transient-transport-error ()
  "Transient transport error retries once without mutating prompt history."
  (let ((calls 0)
        (second-turn-count nil))
    (cl-letf (((symbol-function 'llm-chat-async)
               (lambda (_provider prompt success err-cb &rest _)
                 (cl-incf calls)
                 (if (= calls 1)
                     (funcall err-cb 'network "temporary 502")
                   (setq second-turn-count
                         (length (llm-chat-prompt-interactions prompt)))
                   (funcall success "{\"ok\":true}"))
                 nil)))
      (let* ((prompt (llm-make-chat-prompt "Initial request"))
             (result (llm-test--chat-json-with-retry
                      nil prompt "Test"
                      (lambda (obj) (alist-get "ok" obj nil nil #'string=)))))
        (should (= calls 2))
        (should (= second-turn-count 1))
        (should (eq result t)))))
  ;; Consecutive transport errors stop after 1 retry (2 total calls).
  (let ((calls 0))
    (cl-letf (((symbol-function 'llm-chat-async)
               (lambda (_provider _prompt _success err-cb &rest _)
                 (cl-incf calls)
                 (funcall err-cb 'network "persistent 502")
                 nil)))
      (let ((prompt (llm-make-chat-prompt "Initial request")))
        (should-error
         (llm-test--chat-json-with-retry nil prompt "Test" #'identity))
        (should (= calls 2))))))

(ert-deftest llm-test-defer-confirmation-context-and-empty-alternatives ()
  "Confirmation deferral supplies rejection context and guards empty choices."
  (let* ((frame '((minibuffer . ((active . t) (prompt . "Name: ") (input . "bad")))
                  (selection-active . nil)))
         (catalog (list (make-llm-test--action :kind 'key :value "RET"
                                               :description "Confirm"
                                               :context "minibuffer")
                        (make-llm-test--action :kind 'key :value "C-g"
                                               :description "Cancel"
                                               :context "minibuffer")))
         (choices '((a0 . "Confirm") (a1 . "Cancel")))
         (captured-context nil))
    (cl-letf (((symbol-function 'llm-decide)
               (lambda (_provider _questions context)
                 (setq captured-context context)
                 `((action . ,(make-llm-decision-choice :choice 'a1 :confidence 0.8))))))
      (let ((res (llm-test--defer-confirmation
                  nil frame catalog choices "Base context"
                  (make-llm-decision-bool :confidence 0.15))))
        (should (equal res '(a1 . 0.8)))
        (should (string-match-p "Confirmation deferred" captured-context))
        (should (string-match-p "0.15" captured-context))))
    ;; When no non-confirming alternatives remain, do not invoke llm-decide.
    (let ((called nil))
      (cl-letf (((symbol-function 'llm-decide)
                 (lambda (&rest _) (setq called t) nil)))
        (should (equal (llm-test--defer-confirmation
                        nil frame (list (car catalog)) '((a0 . "Confirm"))
                        "Base context" (make-llm-decision-bool :confidence 0.1))
                       '(stuck . nil)))
        (should-not called)))))


(ert-deftest llm-test-planning-reference-scans-loaded-prefix-mode-maps ()
  "Already-loaded package commands expose :interactive nil *-mode-map bindings."
  (let ((info (llm-test--start-emacs
               :init-forms
               '((defun mypkg-capture ()
                   "Open a mypkg capture buffer."
                   (interactive) nil)
                 (defun mypkg-capture-finalize ()
                   "Finalize the mypkg note."
                   (interactive) nil)
                 (defun mypkg-edit-abort ()
                   "Abort editing the mypkg note."
                   (interactive) nil)
                 (defvar mypkg-capture-mode-map
                   (let ((m (make-sparse-keymap)))
                     (define-key m (kbd "C-c C-c") #'mypkg-capture-finalize)
                     m))
                 (define-minor-mode mypkg-capture-mode
                   "Minor mode for capture buffers."
                   :interactive nil
                   :keymap mypkg-capture-mode-map)
                 (defvar mypkg-edit-mode-map
                   (let ((m (make-sparse-keymap)))
                     (define-key m (kbd "C-c C-k") #'mypkg-edit-abort)
                     m))
                 (define-minor-mode mypkg-edit-mode
                   "Minor mode for edit buffers."
                   :interactive nil
                   :keymap mypkg-edit-mode-map)))))
    (unwind-protect
        (let ((ref (llm-test--planning-reference
                    info "Run mypkg-capture." "Open a note and press C-c C-c to save.")))
          (should (member "C-c C-c" (plist-get ref :keys)))
          (should (member "C-c C-k" (plist-get ref :keys)))
          (should (member "mypkg-capture-finalize" (plist-get ref :commands)))
          (should (string-match-p "C-c C-c -> mypkg-capture-finalize"
                                  (plist-get ref :docs)))
          (should-not (string-match-p "tramp-revert-buffer-with-sudo"
                                      (plist-get ref :docs))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-frame-detects-prefilled-minibuffer-default ()
  "Frame capture distinguishes command-populated minibuffer defaults from edits."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(run-at-time 0 nil (lambda ()
                   (read-string \"Response prompt: \" \"Create a response to this note\")))")
          (sit-for 0.15)
          (let* ((state (llm-test--decision-frame info))
                 (frame (json-parse-string state :object-type 'alist
                                           :false-object nil :null-object nil))
                 (mb (alist-get 'minibuffer frame)))
            (should (eq (alist-get 'active mb) t))
            (should (equal (alist-get 'initial-input mb)
                           "Create a response to this note"))
            (should (eq (alist-get 'is-default mb) t)))
          ;; Once the agent modifies the minibuffer input, is-default becomes nil.
          (llm-test--decision-act
           info (make-llm-test--action :kind 'minibuffer-input
                                       :value " extra"
                                       :description "Append"
                                       :context "minibuffer"))
          (let* ((state (llm-test--decision-frame info))
                 (frame (json-parse-string state :object-type 'alist
                                           :false-object nil :null-object nil))
                 (mb (alist-get 'minibuffer frame)))
            (should-not (alist-get 'is-default mb)))
          ;; Abort and open an empty prompt: empty initial input is not a default.
          (llm-test--decision-act
           info (make-llm-test--action :kind 'key :value "C-g"
                                       :description "Abort" :context "minibuffer"))
          (sit-for 0.1)
          (llm-test--eval-in-emacs
           info "(run-at-time 0 nil (lambda () (read-string \"Title: \")))")
          (sit-for 0.15)
          (let* ((state (llm-test--decision-frame info))
                 (frame (json-parse-string state :object-type 'alist
                                           :false-object nil :null-object nil))
                 (mb (alist-get 'minibuffer frame)))
            (should (eq (alist-get 'active mb) t))
            (should (equal (alist-get 'initial-input mb) ""))
            (should-not (alist-get 'is-default mb))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-decision-questions-defaults-and-negative-assertions ()
  "Confirmation notes pre-populated defaults; supported explains negative checks."
  (let* ((frame '((minibuffer . ((active . t)
                                 (prompt . "Response prompt: ")
                                 (input . "Create a response to this note")
                                 (initial-input . "Create a response to this note")
                                 (is-default . t)
                                 (point-index . 30)))
                  (selection-active . nil)))
         (stage '(:goal "Respond"))
         (check (make-llm-test--action :kind 'verify
                                       :value "No errors occur."
                                       :source '("test-1")))
         (questions (llm-test--decision-questions
                     frame stage "" "No errors occur." check "No errors occur."
                     nil '((verify . "V") (fail . "F") (continue . "C"))
                     nil '((stuck . "Stop"))))
         (conf-q (seq-find (lambda (q) (eq (llm-question-name q) 'confirmation))
                           questions))
         (sup-q (seq-find (lambda (q) (eq (llm-question-name q) 'supported))
                          questions)))
    (should conf-q)
    (should (string-match-p "pre-populated by the command as its default value"
                            (llm-question-instructions conf-q)))
    (should sup-q)
    (should (string-match-p "absence, negative, or conditional"
                            (llm-question-instructions sup-q)))))

(ert-deftest llm-test-progress-review-verify-resolves-stuck-assertion ()
  "Progress review verify status resolves a stuck assertion and logs evidence."
  ;; Review rejects verify while a prerequisite is pending or actions non-empty.
  (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
            ((symbol-function 'llm-chat-async)
             (lambda (_provider _prompt success _error &rest _)
               (funcall success
                        "{\"status\":\"verify\",\"evidence\":\"No errors visible\",\"actions\":[]}")
               nil)))
    (should-error (llm-test--review-decision-progress
                   nil nil "ctx" '(observed "Work") '(:commands () :docs "")))
    (should (eq (plist-get (llm-test--review-decision-progress
                            nil nil "ctx" nil '(:commands () :docs ""))
                           :status)
                'verify)))
  ;; End-to-end decision loop: decision model stuck on negative assertion,
  ;; progress review resolves with verify, and debug log records evidence.
  (let* ((log-file (make-temp-file "llm-test-evidence-log-"))
         (llm-test--current-debug-file log-file)
         (llm-test--decision-max-reviews 1)
         (plan (list :instructions "Verify no errors"
                     :stages
                     (list (list :goal "No errors occur"
                                 :actions
                                 (list (make-llm-test--action
                                        :kind 'verify
                                        :value "No errors occur."
                                        :source '("test-1")))
                                 :requirements nil)))))
    (unwind-protect
        (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) "nil"))
                  ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
                  ((symbol-function 'llm-test--decision-frame)
                   (lambda (_)
                     "{\"selected-window\":{\"number\":0,\"buffer\":\"b\"},\"windows\":[{\"number\":0,\"buffer\":\"b\",\"lines\":[\"ok\"]}],\"minibuffer\":{\"active\":false}}"))
                  ((symbol-function 'llm-test--planner-provider) (lambda (&rest _) 'fake))
                  ((symbol-function 'llm-test--review-decision-progress)
                   (lambda (&rest _)
                     (list :status 'verify :evidence "No errors in UI or echo area" :actions nil)))
                  ((symbol-function 'llm-decide)
                   (lambda (&rest _)
                     `((work . ,(make-llm-decision-bool :confidence 0.95))
                       (supported . ,(make-llm-decision-bool :confidence 0.45))
                       (contradicted . ,(make-llm-decision-bool :confidence 0.05))
                       (action . ,(make-llm-decision-choice :choice 'stuck :confidence 0.8))))))
          (let ((res (llm-test--run-decision-test
                      nil 'emacs "" "No errors occur." plan))
                (logged (with-temp-buffer
                          (insert-file-contents log-file)
                          (buffer-string))))
            (should (llm-test-result-passed-p res))
            (should (string-match-p "\\[Evidence\\] supported:" logged))
            (should (string-match-p "contradicted:" logged))))
      (delete-file log-file))))

(ert-deftest llm-test-structured-schemas-omit-array-bounds-and-reasoning-temperature ()
  "Schemas omit :minItems/:maxItems and reasoning providers omit :temperature."
  (cl-labels ((has-array-bounds-p (node)
                (cond
                 ((not (listp node)) nil)
                 ((or (plist-member node :minItems)
                      (plist-member node :maxItems))
                  t)
                 (t (seq-some #'has-array-bounds-p node)))))
    (should-not (has-array-bounds-p
                 (llm-test--plan-schema '(("setup-1" . "S") ("test-1" . "T")))))
    (should-not (has-array-bounds-p llm-test--action-extension-schema)))
  ;; Non-reasoning provider gets :temperature 0; reasoning provider omits it.
  (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response))))
    (let ((p (llm-test--make-structured-prompt
              'non-reasoning "hi" "ctx" '(:type "object"))))
      (should (equal (llm-chat-prompt-temperature p) 0))))
  (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response reasoning))))
    (let ((p (llm-test--make-structured-prompt
              'reasoning "hi" "ctx" '(:type "object"))))
      (should-not (llm-chat-prompt-temperature p)))))

(ert-deftest llm-test-wait-respects-duration-and-excludes-budget ()
  "Wait parses bounded durations, sleeps that long, and spares action budget."
  (let* ((plan (llm-test--parse-action-plan
                "{\"instructions\":\"Wait\",\"stages\":[{\"goal\":\"Done\",\"actions\":[{\"kind\":\"wait\",\"value\":\"10\",\"description\":\"Wait 10s\",\"optional\":false,\"context\":\"buffer\"},{\"kind\":\"wait\",\"value\":\"120\",\"description\":\"Clamped\",\"optional\":false,\"context\":\"buffer\"},{\"kind\":\"wait\",\"value\":\"soon\",\"description\":\"Default\",\"optional\":false,\"context\":\"buffer\"}],\"checks\":[{\"text\":\"Done\",\"source\":[\"test-1\"]}],\"requirements\":[]}]}"))
         (actions (plist-get (car (plist-get plan :stages)) :actions)))
    (should (= (llm-test--action-value (nth 0 actions)) 10))
    (should (= (llm-test--action-value (nth 1 actions)) 30))
    (should (= (llm-test--action-value (nth 2 actions)) 3))
    (should (string-match-p "10 seconds"
                            (llm-test--action-label (nth 0 actions) nil)))
    (let ((slept nil))
      (cl-letf (((symbol-function 'sit-for) (lambda (secs) (setq slept secs))))
        (should (string-match-p "Waited 10 seconds"
                                (llm-test--decision-act nil (nth 0 actions))))
        (should (= slept 10)))))
  ;; Wait actions do not exhaust llm-test-decision-max-actions up to max-waits.
  (let* ((llm-test-decision-max-actions 2)
         (llm-test--decision-max-waits 5)
         (llm-test--decision-max-reviews 0)
         (calls 0)
         (plan (list :instructions "Wait then verify"
                     :stages
                     (list (list :goal "Ready"
                                 :actions
                                 (list (make-llm-test--action :kind 'wait :value 10
                                                              :description "Wait" :context "buffer")
                                       (make-llm-test--action :kind 'verify :value "Ready"
                                                              :source '("test-1")))
                                 :requirements nil)))))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) "nil"))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 "{\"selected-window\":{\"number\":0,\"buffer\":\"b\"},\"windows\":[{\"number\":0,\"buffer\":\"b\",\"lines\":[\"ok\"]}],\"minibuffer\":{\"active\":false}}"))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-decide)
               (lambda (&rest _)
                 (cl-incf calls)
                 (if (<= calls 3)
                     `((work . ,(make-llm-decision-bool :confidence 0.1))
                       (supported . ,(make-llm-decision-bool :confidence 0.1))
                       (contradicted . ,(make-llm-decision-bool :confidence 0.1))
                       (action . ,(make-llm-decision-choice :choice 'a0 :confidence 0.9)))
                   `((work . ,(make-llm-decision-bool :confidence 0.95))
                     (supported . ,(make-llm-decision-bool :confidence 0.95))
                     (contradicted . ,(make-llm-decision-bool :confidence 0.05))
                     (action . ,(make-llm-decision-choice :choice 'stuck :confidence 0.1)))))))
      (let ((res (llm-test--run-decision-test nil 'emacs "" "Ready." plan)))
        (should (llm-test-result-passed-p res))
        (should (= calls 4)))))
  ;; "10 secs" parses to 10.
  (let* ((plan (llm-test--parse-action-plan
                "{\"instructions\":\"Wait\",\"stages\":[{\"goal\":\"Done\",\"actions\":[{\"kind\":\"wait\",\"value\":\"10 secs\",\"description\":\"Wait 10 secs\",\"optional\":false,\"context\":\"buffer\"}],\"checks\":[{\"text\":\"Done\",\"source\":[\"test-1\"]}],\"requirements\":[]}]}"))
         (actions (plist-get (car (plist-get plan :stages)) :actions)))
    (should (= (llm-test--action-value (nth 0 actions)) 10)))
  ;; Waits past llm-test--decision-max-waits consume budget and trigger review/termination.
  (let* ((llm-test-decision-max-actions 2)
         (llm-test--decision-max-waits 2)
         (llm-test--review-after-actions 1)
         (llm-test--decision-max-reviews 1)
         (review-called nil)
         (calls 0)
         (plan (list :instructions "Wait forever"
                     :stages
                     (list (list :goal "Never ready"
                                 :actions
                                 (list (make-llm-test--action :kind 'wait :value 1
                                                              :description "Wait" :context "buffer")
                                       (make-llm-test--action :kind 'verify :value "Ready"
                                                              :source '("test-1")))
                                 :requirements nil)))))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) "nil"))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 "{\"selected-window\":{\"number\":0,\"buffer\":\"b\"},\"windows\":[{\"number\":0,\"buffer\":\"b\",\"lines\":[\"still waiting\"]}],\"minibuffer\":{\"active\":false}}"))
              ((symbol-function 'sit-for) (lambda (&rest _) nil))
              ((symbol-function 'llm-test--planner-provider) (lambda (&rest _) 'fake))
              ((symbol-function 'llm-test--review-decision-progress)
               (lambda (&rest _)
                 (setq review-called t)
                 (list :status 'reconsider :evidence "Still waiting" :actions nil)))
              ((symbol-function 'llm-decide)
               (lambda (&rest _)
                 (cl-incf calls)
                 `((work . ,(make-llm-decision-bool :confidence 0.1))
                   (supported . ,(make-llm-decision-bool :confidence 0.1))
                   (contradicted . ,(make-llm-decision-bool :confidence 0.1))
                   (action . ,(make-llm-decision-choice :choice 'a0 :confidence 0.9))))))
      (let ((res (llm-test--run-decision-test nil 'emacs "" "Ready." plan)))
        (should-not (llm-test-result-passed-p res))
        (should review-called)
        (should (string-match-p "Decision action budget exhausted"
                                (llm-test-result-reason res)))))))

(ert-deftest llm-test-progress-review-array-wrapped-json-retries-cleanly ()
  "An array-wrapped JSON object triggers a clean schema retry instead of a type crash."
  (let ((calls 0)
        (retry-msg nil))
    (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
              ((symbol-function 'llm-chat-async)
               (lambda (_provider prompt success _error &rest _)
                 (cl-incf calls)
                 (if (= calls 1)
                     (funcall success
                              "[{\"status\":\"recover\",\"evidence\":\"Try again\",\"actions\":[]}]")
                   (setq retry-msg
                         (llm-chat-prompt-interaction-content
                          (car (last (llm-chat-prompt-interactions prompt)))))
                   (funcall success
                            "{\"status\":\"reconsider\",\"evidence\":\"Done\",\"actions\":[]}"))
                 nil)))
      (let ((review (llm-test--review-decision-progress
                     nil nil "ctx" nil '(:commands () :docs ""))))
        (should (= calls 2))
        (should (eq (plist-get review :status) 'reconsider))
        (should (string-match-p "top-level JSON object" retry-msg))))))


(ert-deftest llm-test-json-object-in-array-field-rejected-cleanly ()
  "A JSON object supplied where an array is expected fails cleanly without crashing."
  (should-not (llm-test--json-object-p '(kind . "key")))
  (let* ((obj-as-array (json-parse-string
                        "{\"kind\":\"key\",\"value\":\"C-n\",\"description\":\"down\",\"context\":\"buffer\"}"
                        :object-type 'alist :array-type 'list))
         (part (llm-test--partition-catalog-actions nil nil obj-as-array)))
    (should-not (car part))
    (should (cdr part)))
  (should-error
   (llm-test--parse-action-plan
    "{\"instructions\":\"Bad\",\"stages\":{\"goal\":\"G\",\"actions\":[],\"checks\":[{\"text\":\"C\",\"source\":[\"test-1\"]}],\"requirements\":[]}}")))

(ert-deftest llm-test-planning-reference-preserves-explicit-major-mode-bindings ()
  "Explicitly requested major modes like org-mode are not truncated at 60 docs."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (let ((ref (llm-test--planning-reference
                    info "Enable org-mode." "Use C-c C-t to toggle TODO.")))
          (should (string-match-p "C-c C-t -> org-todo" (plist-get ref :docs)))
          (should (string-match-p "C-c C-c -> org-ctrl-c-ctrl-c"
                                  (plist-get ref :docs))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-disallowed-verbatim-key-blocked-in-planning-and-runtime ()
  "Verbatim mentions of disallowed keys like M-: are rejected in planning and runtime."
  (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
            ((symbol-function 'llm-test--planning-reference)
             (lambda (&rest _)
               '(:modes nil :commands ("next-line") :keys ("C-n")
                        :disallowed-keys ("M-:") :docs "")))
            ((symbol-function 'llm-chat-async)
             (lambda (_provider _prompt success _error)
               (funcall success
                        "{\"instructions\":\"Eval\",\"stages\":[{\"goal\":\"Done\",\"actions\":[{\"kind\":\"key\",\"value\":\"M-:\",\"description\":\"Eval\",\"optional\":false,\"context\":\"buffer\"}],\"checks\":[{\"text\":\"Done\",\"source\":[\"test-1\"]}],\"requirements\":[{\"kind\":\"key\",\"value\":\"M-:\",\"source\":[\"test-1\"]}]}]}")
               nil)))
    (should-error
     (llm-test--plan-decision-actions nil "" "Work without using M-:." t)))
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (let ((err (should-error
                    (llm-test--decision-act
                     info (make-llm-test--action :kind 'key :value "M-:"
                                                 :description "Eval"
                                                 :context "buffer")))))
          (should (string-match-p "disallowed command"
                                  (error-message-string err))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-progress-review-verify-rejects-actions-and-contradictions ()
  "Review rejects verify with actions, and decision loop blocks verify on high contradiction."
  ;; Non-empty actions with verify status must fail validation.
  (cl-letf (((symbol-function 'llm-capabilities) (lambda (_) '(json-response)))
            ((symbol-function 'llm-chat-async)
             (lambda (_provider _prompt success _error &rest _)
               (funcall success
                        "{\"status\":\"verify\",\"evidence\":\"Ok\",\"actions\":[{\"kind\":\"key\",\"value\":\"C-n\",\"description\":\"Move\",\"context\":\"buffer\"}]}")
               nil)))
    (should-error (llm-test--review-decision-progress
                   nil nil "ctx" nil '(:commands () :docs ""))))
  ;; When both supported and contradicted are >= threshold (verdict = continue),
  ;; progress-review 'verify must NOT override the high contradiction.
  (let* ((llm-test--decision-max-reviews 1)
         (llm-test-decision-max-actions 3)
         (calls 0)
         (plan (list :instructions "Check"
                     :stages
                     (list (list :goal "Check"
                                 :actions
                                 (list (make-llm-test--action
                                        :kind 'verify
                                        :value "No errors occur."
                                        :source '("test-1")))
                                 :requirements nil)))))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) "nil"))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 "{\"selected-window\":{\"number\":0,\"buffer\":\"b\"},\"windows\":[{\"number\":0,\"buffer\":\"b\",\"lines\":[\"ERROR\"]}],\"minibuffer\":{\"active\":false}}"))
              ((symbol-function 'llm-test--planner-provider) (lambda (&rest _) 'fake))
              ((symbol-function 'llm-test--review-decision-progress)
               (lambda (&rest _)
                 (list :status 'verify :evidence "Mistakenly verified" :actions nil)))
              ((symbol-function 'llm-decide)
               (lambda (&rest _)
                 (cl-incf calls)
                 `((work . ,(make-llm-decision-bool :confidence 0.95))
                   (supported . ,(make-llm-decision-bool :confidence 0.85))
                   (contradicted . ,(make-llm-decision-bool :confidence 0.85))
                   (action . ,(make-llm-decision-choice :choice 'stuck :confidence 0.8))))))
      (let ((res (llm-test--run-decision-test
                  nil 'emacs "" "No errors occur." plan)))
        (should-not (llm-test-result-passed-p res))
        (should (= calls 2))))))

(ert-deftest llm-test-planning-reference-disallowed-keys-excludes-allowed-bindings ()
  "Keys bound to allowed commands elsewhere (such as C-j) are not globally disallowed."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (let* ((ref (llm-test--planning-reference
                     info "Enable fido-mode." "Press C-x b and confirm."))
               (disallowed (plist-get ref :disallowed-keys)))
          (should (member "M-:" disallowed))
          (should-not (member "C-j" disallowed)))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-decision-frame-waits-for-pending-display ()
  "Decision frames wait for short pending-display delays like fido-mode completion."
  (let ((info (llm-test--start-emacs)))
    (unwind-protect
        (progn
          (llm-test--eval-in-emacs
           info "(progn (get-buffer-create \"alpha-buf\") (get-buffer-create \"beta-buf\") (switch-to-buffer (get-buffer-create \"gamma-buf\")) (fido-mode 1))")
          (llm-test--decision-act
           info (make-llm-test--action :kind 'key :value "C-x b"
                                       :description "Switch buffer"
                                       :context "buffer"))
          (sit-for 0.1)
          (let* ((frame (json-parse-string (llm-test--decision-frame info)
                                           :object-type 'alist
                                           :null-object nil))
                 (mb (alist-get 'minibuffer frame)))
            (should-not (alist-get 'pending-display frame))
            (should (alist-get 'active mb))
            (should (string-match-p "alpha-buf" (or (alist-get 'display mb) "")))))
      (llm-test--stop-emacs info))))

(ert-deftest llm-test-progress-review-resets-stall-counter ()
  "A stall-triggered progress review resets actions-since-progress before the next step."
  (let* ((llm-test--review-after-actions 2)
         (llm-test--decision-max-reviews 2)
         (llm-test-decision-max-actions 6)
         (review-calls 0)
         (act-calls 0)
         (plan (list :instructions "Recover"
                     :stages
                     (list (list :goal "Check"
                                 :actions
                                 (list (make-llm-test--action
                                        :kind 'key :value "C-n"
                                        :description "Next line"
                                        :context "buffer")
                                       (make-llm-test--action
                                        :kind 'verify :value "Done"
                                        :source '("test-1")))
                                 :requirements nil)))))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) "nil"))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 (format "{\"selected-window\":{\"number\":0,\"buffer\":\"b\"},\"windows\":[{\"number\":0,\"buffer\":\"b\",\"lines\":[\"step %d\"]}],\"minibuffer\":{\"active\":false}}"
                         act-calls)))
              ((symbol-function 'llm-test--decision-act)
               (lambda (_ action)
                 (cl-incf act-calls)
                 (format "ran %s" (llm-test--action-value action))))
              ((symbol-function 'llm-test--planner-provider) (lambda (&rest _) 'fake))
              ((symbol-function 'llm-test--review-decision-progress)
               (lambda (&rest _)
                 (cl-incf review-calls)
                 (list :status 'recover :evidence "Try C-p"
                       :actions (list (make-llm-test--action
                                       :kind 'key :value "C-p"
                                       :description "Prev line"
                                       :context "buffer")))))
              ((symbol-function 'llm-decide)
               (lambda (&rest _)
                 (if (>= act-calls 3)
                     `((work . ,(make-llm-decision-bool :confidence 0.95))
                       (supported . ,(make-llm-decision-bool :confidence 0.95))
                       (contradicted . ,(make-llm-decision-bool :confidence 0.05))
                       (action . ,(make-llm-decision-choice :choice 'a0 :confidence 0.9)))
                   `((work . ,(make-llm-decision-bool :confidence 0.95))
                     (supported . ,(make-llm-decision-bool :confidence 0.2))
                     (contradicted . ,(make-llm-decision-bool :confidence 0.1))
                     (action . ,(make-llm-decision-choice :choice 'a0 :confidence 0.9)))))))
      (let ((res (llm-test--run-decision-test nil 'emacs "" "Done" plan)))
        (should (llm-test-result-passed-p res))
        (should (= review-calls 1))
        (should (= act-calls 3))))))

(ert-deftest llm-test-empty-stages-dropped-and-auto-advanced ()
  "Empty no-op stages are filtered during parsing and auto-advanced at runtime."
  ;; Parser drops empty stages when a real stage follows.
  (let ((plan (llm-test--parse-action-plan
               "{\"instructions\":\"Check\",\"stages\":[{\"goal\":\"Pre-initialized by init-forms\",\"actions\":[],\"checks\":[],\"requirements\":[]},{\"goal\":\"Verify\",\"actions\":[],\"checks\":[{\"text\":\"Ready\",\"source\":[\"test-1\"]}],\"requirements\":[]}]}")))
    (should (= (length (plist-get plan :stages)) 1))
    (should (equal (plist-get (car (plist-get plan :stages)) :goal) "Verify")))
  ;; Parser rejects a plan containing only empty stages.
  (should-error
   (llm-test--parse-action-plan
    "{\"instructions\":\"Empty\",\"stages\":[{\"goal\":\"Nothing\",\"actions\":[],\"checks\":[],\"requirements\":[]}]}"))
  ;; Runtime auto-advances past a programmatic empty stage without calling llm-decide.
  (let* ((calls 0)
         (plan (list :instructions "Check"
                     :stages
                     (list (list :goal "Pre-initialized" :actions nil :requirements nil)
                           (list :goal "Verify"
                                 :actions (list (make-llm-test--action
                                                 :kind 'verify :value "Ready"
                                                 :source '("test-1")))
                                 :requirements nil)))))
    (cl-letf (((symbol-function 'llm-test--eval-in-emacs) (lambda (&rest _) "nil"))
              ((symbol-function 'llm-test--decision-key-actions) (lambda (_) nil))
              ((symbol-function 'llm-test--decision-frame)
               (lambda (_)
                 "{\"selected-window\":{\"number\":0,\"buffer\":\"b\"},\"windows\":[{\"number\":0,\"buffer\":\"b\",\"lines\":[\"Ready\"]}],\"minibuffer\":{\"active\":false}}"))
              ((symbol-function 'llm-decide)
               (lambda (&rest _)
                 (cl-incf calls)
                 `((work . ,(make-llm-decision-bool :confidence 0.95))
                   (supported . ,(make-llm-decision-bool :confidence 0.95))
                   (contradicted . ,(make-llm-decision-bool :confidence 0.05))
                   (action . ,(make-llm-decision-choice :choice 'stuck :confidence 0.1))))))
      (let ((res (llm-test--run-decision-test nil 'emacs "" "Ready" plan)))
        (should (llm-test-result-passed-p res))
        (should (= calls 1)))))
  ;; Planning instructions cover empty stages and delete-selection-mode.
  (should (string-match-p "init-forms" llm-test--planning-instructions))
  (should (string-match-p "delete-selection-mode" llm-test--planning-instructions)))

(provide 'llm-test-test)
;;; llm-test-test.el ends here
